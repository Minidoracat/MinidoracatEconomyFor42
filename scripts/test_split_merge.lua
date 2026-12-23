-- One history in two folders: a release from before 42.23 support ran on 42.23, read what the 42.22 folder
-- had and wrote only to the new one. Two trees of raw bytes under the engine's own rules, so that a missing
-- line end, a row cut in half or a file truncated by a failed open look as they do on a disk.
-- Run by scripts/smoke_harness.lua, after test_migration.lua.
local H = ...
local check, storageFile = H.check, H.media .. "/server/MinidoracatEconomy/ECStorage.lua"
local EC = MinidoracatEconomy
local S = EC.Server
local base = getMyDocumentFolder()
local OLDP, NEWP, UIP = base .. "/Lua/", base .. "/mod_storage/minidoracateconomyfor42/", base .. "/mod_storage/minidoracatuifor42/"
local R = "MinidoracatEconomy/"
local JOIN, DONE, HALVES = R .. "migration-merge.json", R .. "migration.json", R .. "migration-merge/"

-- ===== the disk =====
local old, new, switched, folded = {}, {}, false, false
local cut, changes, carried             -- the process dies at the cut-th change of the disk; how many the join took
local deny = {}                         -- "read:<path>", "input:<path>", "output:<path>": answers nothing
local told                              -- has the lie been told?
local lie = {}                          -- { "new"/"old"/"list", path, n, k }: k answers about it, from the n-th, are that it is not there
local fault, hit                        -- { kind, n }: the n-th answer of that kind that could be wrong is; has it been?
local framework = "old"                 -- what the UI framework's reader answers with
local DEAD = {}
local g = {}
for _, name in ipairs({ "fileExists", "getFileReader", "getFileWriter", "getFileInput", "getFileOutput", "cacheFileExists",
    "listFilesInZomboidLuaDirectory", "getModStorage", "require", "pcall" }) do g[name] = _G[name] end
-- A killed process runs nothing more: no handler of the mod may catch it.
function pcall(f, ...)
    local r = { g.pcall(f, ...) }
    if r[1] == false and r[2] == DEAD then error(DEAD, 0) end
    return (table.unpack or unpack)(r)
end
local function changed()
    changes = changes + 1
    if changes == cut then error(DEAD, 0) end
end
local function key(p) return folded and string.lower(p) or p end
local function get(tree, p)
    if not folded then return tree[p] end
    for k, v in pairs(tree) do if key(k) == key(p) then return v, k end end
end
local function set(p, bytes)
    local _, k = get(new, p)
    new[k or p] = bytes
    changed()
end
local function has(tree, p)
    if p == "" or get(tree, p) then return true end
    for k in pairs(tree) do if key(string.sub(k, 1, #p + 1)) == key(p .. "/") then return true end end
    return false
end
local function lies(kind, p)
    if lie[1] ~= kind or lie[2] ~= p then return false end
    lie[3] = lie[3] - 1
    local now = lie[3] <= 0 and lie[3] > -(lie[4] or 1)
    told = told or now
    return now
end
local function wrong(kind)
    if not fault or fault[1] ~= kind then return false end
    fault[2] = fault[2] - 1
    hit = hit or fault[2] == 0
    return fault[2] == 0
end
function fileExists(p)
    if p == base .. "/MinidoracatEconomy.switch" then return switched end
    if string.sub(p, 1, #OLDP) == OLDP then p = string.sub(p, #OLDP + 1); return not lies("old", p) and has(old, p) and not wrong("exists old") end
    if string.sub(p, 1, #NEWP) == NEWP then p = string.sub(p, #NEWP + 1); return not lies("new", p) and has(new, p) and not wrong("exists new") end
    if string.sub(p, 1, #UIP) == UIP then return framework == "taken" end
    return false
end
function cacheFileExists(p) return get(new, p) ~= nil or get(old, p) ~= nil end
local function rows(bytes)
    local out, pos = {}, 1
    while pos <= #bytes do
        local stop = string.find(bytes, "\n", pos, true) or #bytes + 1
        out[#out + 1] = (string.gsub(string.sub(bytes, pos, stop - 1), "\r$", ""))
        pos = stop + 1
    end
    return out
end
function getFileReader(p)
    if deny["read:" .. p] then return nil end
    local bytes, i = get(new, p) or get(old, p), 0
    if not bytes or wrong("read") then return nil end
    if get(new, p) and get(old, p) and wrong("read old") then bytes = get(old, p) end       -- the engine did not see the new one
    local lines, short = rows(bytes), wrong("read short")
    return { readLine = function() i = i + 1; if short and i == #lines then return end return lines[i] end, close = function() end }
end
function getFileWriter(p, _, append)
    if p == R .. "epochs.json.pending.json" then fault = nil end        -- every start's own work begins
    if deny["write:" .. p] or wrong("write") then return nil end
    set(p, append and get(new, p) or "")
    return { writeln = function(_, line)
        set(p, get(new, p) .. string.sub(line, 1, math.floor(#line / 2)))
        set(p, get(new, p) .. string.sub(line, math.floor(#line / 2) + 1) .. "\n")
    end, close = function() end }
end
function getFileInput(p)
    if deny["input:" .. p] or string.find(p, "..", 1, true) then return nil end
    local bytes, pos = get(new, p) or get(old, p), 0
    if not bytes or wrong("input") then return nil end
    if get(new, p) and get(old, p) and wrong("input old") then bytes = get(old, p) end
    return { available = function() return #bytes - pos end, close = function() end,
        skipBytes = function(_, n) if wrong("skip") then return 0 end pos = pos + n; return n end,
        read = function() pos = pos + 1; return not wrong("last byte") and string.byte(bytes, pos) or -1 end,
        transferTo = function(_, o)
            local n, half = #bytes - pos, math.floor((#bytes - pos) / 2)
            set(o.p, get(new, o.p) .. string.sub(bytes, pos + 1, pos + half))
            if deny["full:" .. o.p] then error("disk full") end
            set(o.p, get(new, o.p) .. string.sub(bytes, pos + half + 1))
            if deny["garble:" .. o.p] then new[o.p] = string.gsub(new[o.p], "%d", "x") end
            pos = #bytes
            return n
        end }
end
function getFileOutput(p)
    if deny["output:" .. p] or wrong("output") then return nil end
    set(p, "")
    return { p = p, writeByte = function(_, b) set(p, get(new, p) .. string.char(b)) end, close = function() end }
end
local function names(dir)
    local seen, out = {}, {}
    local trees = lies("list", dir) and { new } or lies("list new", dir) and { old } or has(old, dir) and wrong("list old") and { new }
        or has(new, dir) and wrong("list new") and { old } or { new, old }         -- the engine leaves out a folder it cannot list
    for _, t in ipairs(trees) do for k in pairs(t) do
        local rest = key(string.sub(k, 1, #dir + 1)) == key(dir .. "/") and string.sub(k, #dir + 2)
        if rest and not string.find(rest, "/", 1, true) and not seen[rest] then seen[rest] = true; out[#out + 1] = rest end     -- by case, even where the disk ignores it
    end end
    table.sort(out)
    return { size = function() return #out end, get = function(_, i) return out[i + 1] end }
end
listFilesInZomboidLuaDirectory = names
function getModStorage()
    return { list = function(_, d) if not string.find(d, "..", 1, true) then return names(d) end end, delete = function(_, p)
        local _, k = get(new, p)
        if deny["delete:" .. p] or not k and not folded and new[p] == nil or wrong("delete") then return false end
        new[k or p] = nil
        changed()
        return true
    end }
end
function require(name)
    if name ~= "MinidoracatUI/IniFiles" then return g.require(name) end
    if framework == "gone" then error("module not found") end
    local Files = { MISSING = {} }
    function Files.read(p)
        if deny["older:" .. p] or get(old, p) and wrong("older") then return nil end
        local bytes = framework == "new" and get(new, p) or get(old, p)
        return bytes and rows(bytes) or Files.MISSING
    end
    return Files
end
local said, log = {}, EC.log
EC.log = function(t)
    said[#said + 1] = t; log(t)
    if string.find(t, "migration done", 1, true) then cut, carried, lie, fault = nil, changes, {}, nil end        -- what follows is every start's own work
end
local function heard(text) for _, t in ipairs(said) do if string.find(t, text, 1, true) then return true end end return false end

-- ===== the server =====
local root = ModData.getOrCreate(EC.MODDATA_KEY)
local DAY = 86400000
local E1 = 1765886400000                -- two starts on 42.22, then two of the same release on 42.23
local E2, E3, E4 = E1 + DAY, E1 + 2 * DAY, E1 + 3 * DAY
local function str(n) return string.format("%.0f", n) end
local function doc(t) return EC.jsonEncode(t) end
local function f(...) return table.concat({ ... }, "\n") .. "\n" end
local function row(e, n, more) local h = { epoch = str(e), loadedSeq = 1, n = n }; for k, v in pairs(more or {}) do h[k] = v end return doc(h) end
local function event(e, seq, more)
    local r = { type = "server.note", ts = e + seq, epoch = str(e), realmId = "realm-1", seq = seq }
    for k, v in pairs(more or {}) do r[k] = v end
    return doc(r)
end
local function bind(name, at, more)
    local r = { v = 1, k = "bind", name = name, sid = "76561198000000016", at = at }
    for k, v in pairs(more or {}) do r[k] = v end
    return doc(r)
end
local function world(epoch, more)
    for k in pairs(root) do root[k] = nil end
    if epoch then root.meta = { epoch = str(epoch), seq = 7, schemaVersion = 1, realmId = "realm-1" } end
    root.wallets, root.firstSeen = {}, { bob = 1, alice = 1 }
    for k, v in pairs(more or {}) do root[k] = v end
end
-- The offline merge (companion/src/merge-roots.ts) knows these two texts by their hash; its test uses the same files.
for name, lines in pairs({ catalog = EC.Shop.defaultLines(), whitelist = EC.Codec.defaultLines() }) do
    local h = io.open("companion/test/fixtures/default-" .. name .. ".json", "rb")
    local text = h and h:read("*a")
    if h then h:close() end
    check(text == table.concat(lines, "\n") .. "\n", "SM the offline merge knows the default " .. name .. ".json this version writes")
end
local DEFAULT, CUSTOM = table.concat(EC.Shop.defaultLines(), "\n") .. "\n", nil
do
    local lines, n = EC.Shop.defaultLines(), 0
    for i, line in ipairs(lines) do
        if n == 0 then lines[i], n = string.gsub(line, '"price":%d+', '"price":777', 1) end
    end
    CUSTOM = table.concat(lines, "\n") .. "\n"
    assert(CUSTOM ~= DEFAULT)
end
-- What each file has to be once the two folders are one; every other file stays as it is.
local whole
local function halves(path, a, b) old[R .. path], new[R .. path], whole[R .. path] = a, b, a .. b end
local function fresh()
    old, new, whole, deny, lie, switched, folded, framework, cut, changes = {}, {}, {}, {}, {}, false, false, "old", nil, 0
    halves("epochs.json", f(row(E1, 1), row(E2, 2)), f(row(E3, 3), row(E4, 4)))
    halves("events-20261218.json", f(event(E2, 1), event(E2, 2, { username = "bob" })), f(event(E3, 3, { username = "carol" })))
    halves("audit/202612.json", f(event(E2, 4)), f(event(E3, 5)))
    halves("receipts/bob/202612.json", f(event(E1, 6), event(E2, 7)), f(event(E3, 8), event(E4, 9)))
    halves("market/bob/202612.json", f(event(E2, 10)), f(event(E3, 11)))
    halves("recovery/bob/202612.json", f(event(E2, 12)), f(event(E3, 13)))
    halves("identity/bindings.json", f(bind("bob", E1 + 1), doc({ v = 1, k = "reserve", name = "ghost", at = E2 })), f(bind("carol", E3 + 1)))
    halves("entitlements-journal.json", f(doc({ k = "act", realm = "realm-1", src = "m", acct = "bob", prod = "p", o = "1:2", at = E1 })),
        f(doc({ k = "off", realm = "realm-1", src = "m", acct = "bob", prod = "p", gen = 2 })))
    halves("wanted-memos.json", f(doc({ k = "set", o = "1:3", f = "bob", at = E2, m = "gate" })), f(doc({ k = "del", o = "1:3", f = "bob" })))
    halves("heartbeat.json", f(event(E2, 14)), f(event(E4, 15)))
    whole[R .. "heartbeat.json"] = new[R .. "heartbeat.json"]
    old[R .. "events-20261216.json"] = f(event(E1, 16))
    old[R .. "recovery/ledger/" .. str(E1) .. ".json"], old[R .. "recovery/parts/" .. str(E1) .. ".json"] = f("{}"), f("{}")
    old[R .. "receipts/alice/202612.json"] = f(event(E1, 17))
    old[R .. "icons/cat.png"], old[R .. "catalog.json"] = "png", CUSTOM
    old[R .. "identity/merge-plan.json"], old[R .. "backup.bat"] = f("{}"), "x"
    new[R .. "events-20261219.json"] = f(event(E4, 18, { type = "tx.committed", postings = { { account = "dave", amount = 1 } } }))
    new[R .. "recovery/ledger/" .. str(E3) .. ".json"], new[R .. "receipts/carol/202612.json"] = f("{}"), f(event(E3, 19))
    for k, v in pairs(old) do if not whole[k] and k ~= R .. "identity/merge-plan.json" and k ~= R .. "backup.bat" then whole[k] = v end end
    for k, v in pairs(new) do whole[k] = whole[k] or v end
    world(E4)
end
local function boot()
    said, changes = {}, 0
    assert(loadfile(storageFile))()
    S.AUTHORITY, S.off = true, nil
    return S.initModData()
end
local function copyOf(t) local o = {}; for k, v in pairs(t) do o[k] = v end return o end
local function differs(a, b)
    if folded then
        local x, y = {}, {}
        for k, v in pairs(a) do x[key(k)] = v end
        for k, v in pairs(b) do y[key(k)] = v end
        a, b = x, y
    end
    for k, v in pairs(a) do if b[k] ~= v then return k end end
    for k in pairs(b) do if a[k] == nil then return k end end
end
-- The merged tree, apart from what the starts themselves added: their own rows (only those name a realm),
-- the marker, the emptied note.
local function result()
    local now = copyOf(new)
    now[DONE], now[R .. "epochs.json.pending.json"] = nil, nil
    local lines = rows(now[R .. "epochs.json"] or "")
    while lines[#lines] and string.find(lines[#lines], '"realm"', 1, true) do lines[#lines] = nil end
    now[R .. "epochs.json"] = #lines > 0 and f((table.unpack or unpack)(lines)) or ""
    return now
end
-- Halves may outlive their use until the next start; their list may not.
local function tidy()
    local now = result()
    for k in pairs(now) do if string.sub(k, 1, #HALVES) == HALVES then now[k] = nil end end
    return now
end
-- The next start, with nothing in its way: is everything whole?
local function again(name)
    local kept = copyOf(old)
    deny, lie, switched, cut, fault = {}, {}, false, nil, nil
    world(E4)
    local up = boot()
    local wrong = not up and "off: " .. tostring(S.off) .. " " .. (said[#said - 1] or "") or differs(whole, result()) or differs(kept, old)
        or has(new, "MinidoracatEconomy/migration-merge") and "halves left" or new[JOIN] and "list left" or nil
    if wrong then io.write("  ", name, ": ", tostring(wrong), "\n") end
    return not wrong
end
-- One start that has to join the folders; `edit` changes what they hold (and `whole`) first.
local function joins(name, edit)
    fresh()
    if edit then edit() end
    local before = copyOf(old)
    local up = boot()
    local wrong = up and (differs(whole, result()) or differs(before, old)) or not up and "off: " .. tostring(S.off) .. " " .. (said[#said - 1] or "")
    check(up and not wrong and new[DONE] and not has(new, "MinidoracatEconomy/migration-merge") and not new[JOIN], "SM: " .. name .. (wrong and " [" .. wrong .. "]" or ""))
end
-- One start that has to stay off for `reason`, say `text` and leave both folders exactly as they are.
local function refuses(name, reason, text, edit)
    fresh(); edit()
    local a, b = copyOf(old), copyOf(new)
    local up = boot()
    local wrong = up and "it started" or S.off ~= reason and "off: " .. tostring(S.off) or differs(a, old) or differs(b, new)
        or text and not heard(text) and "said: " .. table.concat(said, " / ") or nil
    check(not wrong, "SM: " .. name .. (wrong and " [" .. tostring(wrong) .. "]" or ""))
end

-- ===== joined in the same start =====
joins("two folders of one server are one history after the same start, the old one untouched")
check(#rows(new[R .. "epochs.json"]) == 5 and S.startIndex == 5 and heard("migration done files="), "SM: and that start is the fifth of five")
do
    local root2 = root
    root2.identity = root2.identity or {}
    EC.Identity.init(root2)
    check(EC.Identity.account("bob") == "bob" and EC.Identity.account("carol") == "carol" and EC.Identity.account("ghost") == nil,
        "SM: names of both halves are known, and a name reserved on 42.22 is still reserved")
    local n = #rows(new[R .. "epochs.json"])
    root.meta = { epoch = root.meta.epoch, seq = 9, schemaVersion = 1, realmId = "realm-1" }
    check(boot() and #rows(new[R .. "epochs.json"]) == n + 1 and not heard("migration done"), "SM: the next start joins nothing again")
end
joins("a last row without its line end does not run into the next one", function()
    local p = R .. "receipts/bob/202612.json"
    old[p] = string.sub(old[p], 1, -2); new[p] = string.sub(new[p], 1, -2)
    p = R .. "epochs.json"
    old[p] = string.sub(old[p], 1, -2)
end)
joins("a settings file that is only Economy's own default gives way to the one of the host", function()
    old[R .. "whitelist.json"] = f("{", '  "categories": ["Food"],', '  "types": [],', '  "excludeTypes": []', "}")
    new[R .. "whitelist.json"] = table.concat(EC.Codec.defaultLines(), "\r\n") .. "\r\n"
    new[R .. "catalog.json"] = DEFAULT
    whole[R .. "whitelist.json"] = old[R .. "whitelist.json"]
end)
check(heard("catalog.json of the 42.22 folder is used") and heard("whitelist.json of the 42.22 folder is used"), "SM: and the log says which one is used")
joins("settings changed in the new folder stay, and so does the host's file of daily caps", function()
    new[R .. "catalog.json"] = string.gsub(CUSTOM, "777", "555")
    old[R .. "source-caps.json"], new[R .. "source-caps.json"] = f('{"a":1}'), f('{"a":2}')
    whole[R .. "catalog.json"], whole[R .. "source-caps.json"] = new[R .. "catalog.json"], new[R .. "source-caps.json"]
end)
check(heard("catalog.json of the new folder stays in use") and heard("source-caps.json of the new folder stays in use"), "SM: and the log says so")
joins("an account only an event of the new folder names is joined too", function()
    halves("receipts/dave/202612.json", f(event(E2, 30)), f(event(E4, 31)))
end)
do      -- the engine does not list the new folder, twice in a row
    local wrong = 0
    for n = 1, 12 do
        fresh(); halves("receipts/dave/202612.json", f(event(E2, 30)), f(event(E4, 31)))
        lie = { "list new", "MinidoracatEconomy", n, 2 }
        if boot() and differs(whole, result()) then wrong = wrong + 1 end
    end
    check(wrong == 0, "SM: nor is that event missed when the new folder cannot be listed for a moment")
end
joins("nor is one forgotten that only the old login journal names", function()
    old[R .. "identity/bindings.json"] = f(bind("only", E1 + 1)); new[R .. "identity/bindings.json"] = f(bind("carol", E3 + 1))
    whole[R .. "identity/bindings.json"] = old[R .. "identity/bindings.json"] .. new[R .. "identity/bindings.json"]
    halves("recovery/only/202612.json", f(event(E2, 30)), f(event(E4, 31)))
end)
joins("nor one that only a player's start in the new ledger names", function()
    halves("receipts/erin/202612.json", f(event(E2, 30)), f(event(E4, 31)))
    local p = R .. "recovery/ledger/" .. str(E4) .. ".json"
    new[p] = f(doc({ t = "recovery.ledger", v = 1, k = "start", l = "erin", s = 1, life = 1 })) .. '{"k":"cl'; whole[p] = new[p]
end)
joins("a save that remembers the starts of both folders, and one from before them", function()
    root.meta.history = { { epoch = str(E1 - 5), loadedSeq = 0 }, { epoch = str(E1), loadedSeq = 0 }, { epoch = str(E2), loadedSeq = 1 }, { epoch = str(E3), loadedSeq = 1 } }
end)
joins("a file only the old folder has gets the line end it lacks, or the next row would run into its last", function()
    for _, p in ipairs({ R .. "receipts/alice/202612.json", R .. "events-20261216.json" }) do
        old[p] = string.sub(old[p], 1, -2); whole[p] = old[p] .. "\n"
    end
end)
joins("the login journal counts even where its folder cannot be listed", function()
    lie = { "list", R .. "identity", 1, 99 }; new[R .. "identity/bindings.json"] = nil; whole[R .. "identity/bindings.json"] = old[R .. "identity/bindings.json"]
end)
joins("an old folder without a heartbeat is known by its last event", function() old[R .. "heartbeat.json"] = nil end)
joins("a world whose last save is from before the split takes both halves, and reports the starts it lost", function() world(E2) end)
check(#S.crashedEpochs == 2, "SM: both starts of the new folder are reported as rolled back")
joins("rows from before starts were numbered can lead the file", function()
    old[R .. "epochs.json"] = f(doc({ epoch = str(E1), loadedSeq = 1 }), doc({ epoch = str(E2), loadedSeq = 1 }))
    new[R .. "epochs.json"] = f(row(E3, 1), row(E4, 2))
    whole[R .. "epochs.json"] = old[R .. "epochs.json"] .. new[R .. "epochs.json"]
end)
do      -- a full epochs.json: the first start on 42.23 kept its last 30 rows and added its own
    local function long(edit)
        local all = {}
        for i = 1, 58 do all[i] = row(E1 - DAY + i * 1000, i) end       -- no event file is left from that day
        all[59], all[60] = row(E1, 59), row(E2, 60)
        old[R .. "epochs.json"] = f((table.unpack or unpack)(all))
        local tail = {}
        for i = 31, 60 do tail[#tail + 1] = all[i] end
        tail[31], tail[32] = row(E3, 61), row(E4, 62)
        if edit then edit(tail) end
        new[R .. "epochs.json"] = f((table.unpack or unpack)(tail))
        whole[R .. "epochs.json"] = new[R .. "epochs.json"]
    end
    joins("an epochs.json that was trimmed at the split is whole already", long)
    -- 42.22 runs once more while the joining is half done, and its start reaches one file or another
    local E5 = E4 + DAY
    for i, rerun in ipairs({
        function() old[R .. "epochs.json"] = old[R .. "epochs.json"] .. row(E5, 61) .. "\n" end,
        function() old[R .. "recovery/ledger/" .. str(E5) .. ".json"] = f("{}") end,
        function() old[R .. "events-20261221.json"] = f(event(E5, 1)) end,
        function() old[R .. "heartbeat.json"] = f(event(E5, 1)) end,
    }) do for _, trimmed in ipairs({ true, false }) do
        fresh(); if trimmed then long() end
        boot(); fresh(); if trimmed then long() end
        cut = carried - 40; g.pcall(boot); cut = nil; assert(new[JOIN] and not new[DONE]); world(E4)
        local kept, was = copyOf(new), copyOf(old)
        rerun()
        local wrong = boot() and "it started" or S.off ~= "migration" and S.off or not heard("42.22 may have run since") and "not said" or differs(kept, new)
        old = was
        check(not wrong and again("42.22 again " .. i), "SM: 42.22 ran while the joining was half done: " .. i .. (trimmed and " trimmed" or "") .. (wrong and " [" .. wrong .. "]" or ""))
    end end
    fresh(); long(); boot(); fresh(); long(); cut = carried - 40; g.pcall(boot); cut = nil; assert(new[JOIN] and not new[DONE]); world(E4)
    old[R .. "epochs.json"] = string.gsub(old[R .. "epochs.json"], '"loadedSeq":1', '"loadedSeq":2', 1)
    check(not boot() and heard("not as it was when the joining began"), "SM: nor does another epochs.json of as many rows, which is not joined itself")
    fresh(); boot()
    check(not heard("WARNING"), "SM: and no record is called missing once the 42.22 folder has been taken over")
    refuses("a copy of the first rows is no trimmed file", "both", "repeats", function() long(function(t) table.remove(t, 1) end) end)
    refuses("nor is one whose rows differ from the old ones", "both", "does not start with the last rows", function() long(function(t) t[30] = row(E2, 60, { loadedSeq = 9 }) end) end)
    refuses("a start of 42.22 after the split is found behind a trimmed file", "both", "does not follow", function()
        long(); old[R .. "epochs.json"] = old[R .. "epochs.json"] .. row(E3 + 5, 61) .. "\n"
    end)
end
joins("two names in one folder, where case is ignored, are not joined twice", function() folded = true; root.firstSeen.Bob = 1 end)
refuses("one folder of old records that is overlooked once does not make the old folder an empty one", "both", "epochs.json is not in the old folder", function()
    old = { [R .. "receipts/bob/202612.json"] = old[R .. "receipts/bob/202612.json"] }; lie = { "old", R .. "receipts", 1 }
end)
do      -- the old folder holds nothing of Economy's: there is nothing to join
    fresh(); old = { [R .. "cache/srv_coin_abc.png"] = "x" }; world(E4); new[R .. "epochs.json"] = whole[R .. "epochs.json"]
    local before = copyOf(new)
    check(boot() and not new[DONE] and new[R .. "receipts/bob/202612.json"] == before[R .. "receipts/bob/202612.json"], "SM: an old folder with only a client's icon cache is no second history")
    check(EC.Storage.ready() and not heard("WARNING"), "SM: and Economy keeps running")
    old[R .. "epochs.json"] = f(row(E1, 1))
    check(not EC.Storage.ready(), "SM: until records appear there")
    old[R .. "epochs.json"] = nil; assert(EC.Storage.ready()); old[R .. "durable.json"] = f("{}")
    check(EC.Storage.state() == "companion", "SM: or the deposit companion does")
    old[R .. "durable.json"] = nil; assert(EC.Storage.ready()); old[R .. "inbox/dep-1.json"] = f("{}")
    check(EC.Storage.state() == "companion", "SM: or an order arrives in that folder")
    old[R .. "inbox/dep-1.json"] = nil; assert(EC.Storage.ready()); old[R .. "source-caps.json"] = f("{}")
    check(#EC.Storage.read(R .. "source-caps.json", 9) == 0, "SM: a file that turns up there is not read as one of ours")
end

-- ===== the caps file alone =====
do
    fresh(); new = { [R .. "source-caps.json"] = f('{"a":2}') }; old[R .. "source-caps.json"] = f('{"a":1}'); world(E2)
    check(boot() and new[R .. "source-caps.json"] == f('{"a":2}') and new[R .. "receipts/bob/202612.json"] == old[R .. "receipts/bob/202612.json"] and new[DONE],
        "SM: a caps file put into the new folder before the first start there stays, and the old records come over")
end

-- ===== not certain: both folders stay as they are =====
local function append(tree, path, line) return function() local t = tree == "old" and old or new; t[R .. path] = (t[R .. path] or "") .. line .. "\n" end end
refuses("42.22 ran again after the split", "both", "does not follow", append("old", "epochs.json", row(E3 + 5, 3)))
refuses("a file of 42.22 has rows from after the split", "both", "newer than the split", append("old", "receipts/bob/202612.json", event(E3 + 5, 40)))
refuses("the old folder has a ledger from after the split", "both", "newer than the split", append("old", "recovery/ledger/" .. str(E3 + 5) .. ".json", "{}"))
refuses("both have the ledger of one start", "both", "differs between the folders", append("new", "recovery/ledger/" .. str(E1) .. ".json", '{"k":"start"}'))
refuses("the parts of one start differ", "both", "differs between the folders", append("new", "recovery/parts/" .. str(E1) .. ".json", '{"k":"start"}'))
local function started(epoch) return event(epoch, 0, { type = "server.started", loadedSeq = 1 }) end
refuses("a start that never got into epochs.json is found by its ledger", "both", "of a start that epochs.json does not list", function()
    new[R .. "epochs.json"], new[R .. "identity/bindings.json"] = f(row(E4, 3)), f(bind("carol", E4 + 1))
end)
refuses("or by its first event", "both", "is a start that epochs.json does not list", function()
    new[R .. "epochs.json"], new[R .. "recovery/ledger/" .. str(E3) .. ".json"] = f(row(E4, 3)), nil
    new[R .. "identity/bindings.json"] = f(bind("carol", E4 + 1)); append("new", "events-20261218.json", started(E3))()
end)
refuses("the old folder is of another copy of this server", "both", "remembers a start neither folder lists", function()
    root.meta.history = { { epoch = str(E1), loadedSeq = 0 }, { epoch = str(E2 + 5), loadedSeq = 1 }, { epoch = str(E3), loadedSeq = 1 } }
end)
refuses("a start is missing between the halves", "both", "has number", function() new[R .. "epochs.json"] = f(row(E4, 4)) end)
refuses("the first starts are missing from the old half", "both", "has number 2", function()
    old[R .. "epochs.json"] = f(row(E1, 2), row(E2, 3)); new[R .. "epochs.json"] = f(row(E3, 4), row(E4, 5))
end)
refuses("the new epochs.json is an older copy of the old one", "both", "no start of its own", function() new[R .. "epochs.json"] = f(row(E1, 1)); world(E1) end)
refuses("the new epochs.json has the old rows and its own", "both", "repeats 2 rows", function() new[R .. "epochs.json"] = whole[R .. "epochs.json"] end)
refuses("a start of the new folder has no number", "both", "of the new folder has no number", function()
    old[R .. "epochs.json"] = f(doc({ epoch = str(E1), loadedSeq = 1 }), doc({ epoch = str(E2), loadedSeq = 1 }))
    new[R .. "epochs.json"] = f(doc({ epoch = str(E3), loadedSeq = 1 }), doc({ epoch = str(E4), loadedSeq = 1 }))
end)
refuses("a start is no number", "both", "no number", function() new[R .. "epochs.json"] = f(doc({ epoch = "x", loadedSeq = 1, n = 3 })) end)
refuses("the old epochs.json is empty", "both", "epochs.json", function() old[R .. "epochs.json"] = "" end)
refuses("the old epochs.json is gone but its records are not", "both", "epochs.json is not in the old folder", function() old[R .. "epochs.json"] = nil end)
refuses("the old epochs.json is damaged", "both", "epochs.json of the old folder", append("old", "epochs.json", '{"epoch":'))
refuses("the files share a row", "both", "is in the old folder too", append("new", "recovery/bob/202612.json", event(E2, 12)))
for _, name in ipairs({ "events-20261218.json", "receipts/bob/202612.json", "recovery/bob/202612.json", "entitlements-journal.json", "wanted-memos.json" }) do
    refuses("a row of the old " .. name .. " is cut short", "both", "damaged", function() local p = R .. name; old[p] = string.sub(old[p], 1, -5) end)
    refuses("a row of the new " .. name .. " is cut short", "both", "damaged", function() local p = R .. name; new[p] = string.sub(new[p], 1, -5) end)
    refuses("two rows of the old " .. name .. " ran into each other", "both", "damaged", append("old", name, "{}{}"))
end
refuses("a damaged event only the new folder has", "both", "damaged", append("new", "events-20261219.json", '{"type":'))
refuses("an event of another world", "both", "another world", append("new", "events-20261219.json", event(E4, 41, { realmId = "realm-2" })))
refuses("a receipt of another world", "both", "another world", append("new", "receipts/bob/202612.json", event(E4, 41, { realmId = "realm-2" })))
refuses("a paid slot of another world", "both", "another world", append("new", "entitlements-journal.json", doc({ k = "off", realm = "realm-2", src = "m", acct = "bob", prod = "p", gen = 3 })))
refuses("so has the paid slot journal only the new folder has", "both", "another world", function()
    old[R .. "entitlements-journal.json"] = nil; append("new", "entitlements-journal.json", doc({ k = "off", realm = "realm-2", src = "m", acct = "bob", prod = "p", gen = 3 }))()
end)
for i, row in ipairs({ { "realm-2", "realm-1" }, { "realm-1", "realm-2" } }) do
    refuses("nor may a paid slot name two worlds (" .. i .. ")", "both", "another world", append("new", "entitlements-journal.json",
        doc({ k = "off", realm = row[1], realmId = row[2], src = "m", acct = "bob", prod = "p", gen = 3 })))
end
refuses("and the one both folders hold alike", "both", "another world", function()
    local p = R .. "entitlements-journal.json"
    old[p] = f(doc({ k = "off", realm = "realm-2", src = "m", acct = "bob", prod = "p", gen = 3 })); new[p] = old[p]
end)
for _, name in ipairs({ "entitlements-journal.json", "wanted-memos.json" }) do
    local reader = getFileReader
    refuses("a new " .. name .. " that cannot be read is not taken for a good one", "both", name .. " cannot be read whole", function()
        old[R .. name] = nil; getFileReader = function(p, create) if p ~= R .. name then return reader(p, create) end end
    end)
    getFileReader = reader
end
for _, both in ipairs({ true, false }) do
    refuses("the new heartbeat is another world's", "both", "heartbeat.json of the new folder", function()
        new[R .. "heartbeat.json"] = f(event(E4 + 9, 15, { realmId = "realm-2" })); if not both then old[R .. "heartbeat.json"] = nil end
    end)
    refuses("the new heartbeat has a row too many", "both", "heartbeat.json of the new folder", function()
        append("new", "heartbeat.json", "")(); if not both then old[R .. "heartbeat.json"] = nil end
    end)
end
refuses("so has the memo list only the new folder has", "both", "wanted-memos.json row 1 of the new folder is damaged", function()
    old[R .. "wanted-memos.json"], new[R .. "wanted-memos.json"] = nil, '{"k":"set","o":"1:1"'
end)
refuses("42.22 ran after the split and only its events say so", "both", "newer than the split", function()
    old[R .. "events-20261221.json"] = f(event(E4 + DAY, 1))
end)
joins("the server went down while it wrote the old heartbeat", function() old[R .. "heartbeat.json"] = '{"ts":1766059' end)
joins("or just before it wrote it", function() old[R .. "heartbeat.json"] = "" end)
refuses("then there has to be a new one", "both", "heartbeat.json of the old folder is damaged", function() old[R .. "heartbeat.json"], new[R .. "heartbeat.json"] = "", nil end)
joins("notes of an earlier move in the old folder mean nothing", function() old[R .. "migration-plan.json"], old[JOIN] = f("x", "end"), f("{}", "end") end)
joins("a name the storage does not open stays behind", function() old[R .. "icons/cat..1.png"], old[R .. "icons/Aux.v2.png"], old[R .. "receipts/bob/com1.json"] = "png", "png", "{}" end)
check(heard("leaves MinidoracatEconomy/icons/cat..1.png") and heard("leaves MinidoracatEconomy/icons/Aux.v2.png") and heard("leaves MinidoracatEconomy/receipts/bob/com1.json"), "SM: and the log says so")
refuses("the last old event cannot be read, and there is no old heartbeat", "both", "cannot be read", function()
    old[R .. "heartbeat.json"], old[R .. "events-20261218.json"], old[R .. "events-20261219.json"] = nil, nil, nil
    old[R .. "events-20261217.json"] = f(event(E1, 21, { realmId = "realm-2" })); deny["older:" .. R .. "events-20261217.json"] = true
end)
refuses("the old folder is another world's", "both", "does not name this world", function() old[R .. "heartbeat.json"] = f(event(E2, 14, { realmId = "realm-2" })) end)
refuses("so is its last event, and it has no heartbeat", "both", "does not name this world", function()
    old[R .. "heartbeat.json"] = nil; append("old", "events-20261218.json", event(E2, 20, { realmId = "realm-2" }))()
end)
refuses("no event says whose the new folder is", "both", "names its world", function() new[R .. "events-20261218.json"], new[R .. "events-20261219.json"] = nil, nil end)
refuses("the save is another world's", "both", "another world", function() root.meta.realmId = "realm-2" end)
refuses("the save is of a start neither folder knows", "files", "does not know this world", function() world(E4 + 5) end)
refuses("a world without Economy takes over nobody's history", "fresh", nil, function() world(nil) end)
refuses("the old heartbeat is the later one", "both", "is not the later one", function() old[R .. "heartbeat.json"] = f(event(E4 + 5, 14)); old[R .. "heartbeat.json"] = string.gsub(old[R .. "heartbeat.json"], str(E4 + 5) .. '"', str(E2) .. '"') end)
refuses("a name reserved on 42.22 was bound since", "both", "binds a reserved name", append("new", "identity/bindings.json", bind("ghost", E4)))
refuses("the login journal goes back in time", "both", "back in time", append("old", "identity/bindings.json", bind("bob", E1)))
refuses("the new login rows are older than the split", "both", "older than the first start", function() new[R .. "identity/bindings.json"] = f(bind("carol", E2 + 1)) end)
refuses("an account was combined with two others", "both", "contradicts", function()
    local function off(into) return doc({ v = 1, k = "disable", name = "bob", into = into, by = "a", reason = "r", mergeId = "1:2", at = E4 }) end
    new[R .. "identity/bindings.json"] = new[R .. "identity/bindings.json"] .. f(off("x"), off("y"))
end)
refuses("one of the login journals is empty", "both", "bindings.json of the new folder", function() new[R .. "identity/bindings.json"] = "" end)
refuses("so is the other one", "both", "bindings.json of the old folder", function() old[R .. "identity/bindings.json"] = "" end)
refuses("the new login rows have no date", "both", "can be dated", function() new[R .. "identity/bindings.json"] = f(doc({ v = 1, k = "transfer", at = E3 })) end)
refuses("more login rows than Economy reads", "both", "too many rows", function() new[R .. "identity/bindings.json"] = string.rep(f(bind("carol", E3 + 1)), 100000) end)
refuses("a login row nobody knows", "both", "unknown kind", append("old", "identity/bindings.json", doc({ v = 1, k = "other", name = "bob", at = E2 + 1 })))
refuses("two events combine accounts in a circle", "both", "contradicts another", function()
    for _, pair in ipairs({ { "a", "b" }, { "b", "a" } }) do
        append("new", "events-20261219.json", event(E4, 42, { type = "identity.merged", alias = pair[1], into = pair[2], mergeId = "1:2" }))()
    end
end)
local function merged(into, id) return event(E4, 42 + id, { type = "identity.merged", alias = "a", into = into, mergeId = "1:" .. id }) end
refuses("an account was combined twice, with two others", "both", "contradicts another", append("new", "events-20261219.json", merged("b", 1) .. "\n" .. merged("c", 2)))
joins("an account combined once more after its world was rolled back is no contradiction", function()
    append("new", "events-20261219.json", merged("b", 1) .. "\n" .. merged("b", 2))(); whole[R .. "events-20261219.json"] = new[R .. "events-20261219.json"]
end)
refuses("too many paid slot rows", "both", "too many rows", function()
    local p = R .. "entitlements-journal.json"
    new[p] = string.rep(new[p], 10000)
end)
refuses("a memo row is not one", "both", "damaged", append("new", "wanted-memos.json", '{"k":"set","o":"1:3"}'))
refuses("a file nobody knows differs", "both", "differs between the folders", function() old[R .. "notes.json"], new[R .. "notes.json"] = f("1"), f("2") end)
refuses("an icon was put into the new folder", "both", "put it aside", function() new[R .. "icons/cat.png"] = "png2" end)
refuses("a name 42.23 cannot open", "both", "cannot open", function() old[R .. "receipts/con/202612.json"] = f(event(E1, 1)); root.firstSeen.con = 1 end)
do      -- also where the engine fails to see that folder once
    local started, n = false, 0
    repeat
        n = n + 1; fresh(); old[R .. "receipts/con/202612.json"] = f(event(E1, 1)); root.firstSeen.con = 1; lie, told = { "old", R .. "receipts/con", n }, false
        started = boot() or started
    until not told
    check(n > 2 and not started, "SM: nor does one wrong answer about that folder leave it behind")
end
joins("once its owner has put acct. in front of it there, it can", function() root.firstSeen.con = 1; halves("receipts/acct.con/202612.json", f(event(E1, 1)), f(event(E3, 2))) end)
for _, tree in ipairs({ "old", "new" }) do
    refuses("an unfinished write in the " .. tree .. " folder", "both", "unfinished write", append(tree, "identity/bindings.json.pending.json", "previous-lines=1"))
    for _, trace in ipairs({ "durable.json", "identity/whitelist.json", "companion-state/orders.json", "inbox/dep-1.json" }) do
        refuses("the deposit companion used the " .. tree .. " folder: " .. trace, "companion", nil, append(tree, trace, "{}"))
    end
end
do      -- nor may an order wait anywhere else the old records are taken over
    fresh(); new = { [R .. "source-caps.json"] = f('{"a":2}'), [R .. "inbox/dep-1.json"] = f("{}") }; world(E2)
    local before = copyOf(new)
    check(not boot() and S.off == "companion" and not differs(before, new), "SM: an order in the new folder stops the plain copy too")
end
joins("an item list an admin has set back to the default is a choice", function()
    old[R .. "whitelist.json"], new[R .. "whitelist.json"] = f("{}"), table.concat(EC.Codec.defaultLines(), "\n") .. "\n"; whole[R .. "whitelist.json"] = new[R .. "whitelist.json"]
    append("new", "events-20261219.json", event(E4, 43, { type = "admin.whitelist", field = "exclude", actor = "boss" }))(); whole[R .. "events-20261219.json"] = new[R .. "events-20261219.json"]
end)
joins("reading the default again is none", function()
    new[R .. "catalog.json"] = DEFAULT
    append("new", "events-20261219.json", event(E4, 43, { type = "admin.catalog", field = "reload", actor = "boss" }))(); whole[R .. "events-20261219.json"] = new[R .. "events-20261219.json"]
end)
joins("the file Economy keeps in its own inbox is not the companion's", function() append("new", "inbox/ec-listing.txt", "x")(); whole[R .. "inbox/ec-listing.txt"] = "x\n" end)
refuses("the pause marker is there", "switch", nil, function() switched = true end)
refuses("the UI framework has no such reader", "both", "epochs.json of the old folder", function() framework = "gone" end)
refuses("the engine lets it read only the new files", "both", "no start of its own", function() framework = "new" end)
refuses("the UI framework has a folder of that name itself", "both", "epochs.json of the old folder", function() framework = "taken" end)
for _, name in ipairs({ "events-20261218.json", "identity/bindings.json", "heartbeat.json", "recovery/bob/202612.json" }) do
    refuses("the old " .. name .. " cannot be read", "both", "cannot be read", function() deny["older:" .. R .. name] = true end)
    refuses("the new " .. name .. " cannot be read", "both", "cannot be read", function() deny["read:" .. R .. name] = true end)
end

-- ===== the disk fails on the way =====
-- One failure at each call that opens a file: that start may stay off, but nothing is lost, and the next
-- start ends in the same tree.
do
    local tried, bad = 0, 0
    fresh()
    local paths = {}
    for path in pairs(whole) do paths[#paths + 1] = path end
    for i = 1, 40 do paths[#paths + 1] = HALVES .. "half-" .. i .. ".json" end
    paths[#paths + 1], paths[#paths + 2] = JOIN, DONE
    for _, kind in ipairs({ "input:", "output:", "write:", "full:", "delete:", "read:" }) do
        for _, path in ipairs(paths) do
            fresh(); deny[kind .. path] = true
            tried = tried + 1
            if boot() and differs(whole, tidy()) or not again(kind .. path) then bad = bad + 1 end
        end
    end
    check(tried > 200 and bad == 0, "SM: a file that does not open, a full disk or a refused delete loses nothing: " .. tried .. " tried, " .. bad .. " bad")
end
do      -- once, the engine says that something is not there although it is
    local tried, bad = 0, 0
    local function one(kind, path, n, after, long)
        fresh()
        if after then cut = after; g.pcall(boot); cut = nil; world(E4) end
        lie, told = { kind, path, n, long }, false
        local up = boot()
        if not told then return false end                       -- it was not asked that often
        tried = tried + 1
        local now = tidy()
        if long then now[JOIN] = nil end        -- two wrong answers can leave it; the next start clears it
        if up and differs(whole, now) or not again(kind .. ":" .. path .. " " .. n .. " " .. tostring(after)) then bad = bad + 1 end
        return true
    end
    fresh()
    local paths = {}
    for path in pairs(whole) do paths[#paths + 1] = path end
    for _, path in ipairs({ JOIN, DONE, HALVES .. "half-20.json", "MinidoracatEconomy/migration-merge", "MinidoracatEconomy" }) do paths[#paths + 1] = path end
    for _, kind in ipairs({ "new", "old" }) do for _, path in ipairs(paths) do
        for n = 1, 40 do if not one(kind, path, n) then break end end
        for n = 1, 40 do if not one(kind, path, n, 100) then break end end
        for n = 1, kind == "new" and 40 or 0 do if not one(kind, path, n, nil, 2) then break end end
        for n = 1, kind == "new" and 40 or 0 do if not one(kind, path, n, 100, 2) then break end end
    end end
    for _, dir in ipairs({ "", "/audit", "/identity", "/icons", "/recovery/ledger", "/recovery/parts", "/receipts/bob", "/receipts/alice", "/market/bob", "/recovery/bob", "/migration-merge" }) do
        for n = 1, 9 do if not one("list", "MinidoracatEconomy" .. dir, n) then break end end
        for n = 1, 9 do if not one("list", "MinidoracatEconomy" .. dir, n, 100) then break end end
    end
    check(tried > 300 and bad == 0, "SM: one wrong answer about what is there loses nothing: " .. tried .. " tried, " .. bad .. " bad")
end
do      -- every single answer the engine gives, wrong once: on the way, after a power cut, and when only the clearing up is left
    local step, tried, bad = os.getenv("SM_ALL") and 1 or 13, 0, 0
    local places = { function() end }
    for _, i in ipairs(os.getenv("SM_ALL") and { 20, 45, 60, 75, 90, 105, 120, 135, 150 } or { 60, 120 }) do
        places[#places + 1] = function() cut = i; g.pcall(boot); cut = nil; world(E4) end
    end
    places[#places + 1] = function() deny["delete:" .. JOIN] = true; assert(not boot() and new[DONE]); deny = {}; world(E4) end
    for at, place in ipairs(places) do
        for _, kind in ipairs({ "exists new", "exists old", "read", "read old", "read short", "older", "list old", "list new",
            "input", "input old", "skip", "last byte", "write", "output", "delete" }) do
            for n = 1 + at % step, 99999, step do
                fresh(); place()
                fault, hit = { kind, n }, false
                local kept, up = copyOf(old), boot()
                fault = nil
                if not hit then break end
                tried = tried + 1
                local now = tidy(); now[JOIN] = nil
                if up and differs(whole, now) or differs(kept, old) or not again(kind .. " " .. n .. " at " .. at) then
                    bad = bad + 1; io.write("  ", kind, " ", n, " at ", at, ": ", tostring(up), " ", tostring((differs(whole, now))), "\n")
                end
            end
        end
    end
    check(tried > 150 and bad == 0, "SM: any one wrong answer of the engine, wherever it comes, loses nothing: " .. tried .. " tried, " .. bad .. " bad")
end
do      -- a joined file that did not arrive as it was written
    local bad = 0
    for _, name in ipairs({ "identity/bindings.json", "epochs.json", "recovery/bob/202612.json" }) do
        fresh(); deny["garble:" .. R .. name] = true
        if boot() or S.off ~= "migration" or not heard("does not hold every row") or not again("garbled " .. name) then bad = bad + 1 end
    end
    check(bad == 0, "SM: a joined file is compared with both halves before they go")
end
do      -- the owner's own files in a folder of that name
    fresh(); new[HALVES .. "5.json"], new["MinidoracatEconomy/merge/1.json"] = f("mine"), f("too")
    check(boot() and new[HALVES .. "5.json"] == f("mine") and new["MinidoracatEconomy/merge/1.json"] == f("too") and new[DONE], "SM: a file of the owner's beside the halves is left alone")
end
do      -- the halves are set aside and looked at again before anything else changes
    for _, kind in ipairs({ "garble:", "full:", "input:" }) do
        fresh()
        local before, path = copyOf(new), kind == "input:" and R .. "receipts/bob/202612.json"
        for i = 1, 40 do deny[kind .. (path or HALVES .. "half-" .. i .. ".json")] = true end
        check(not boot() and S.off == "both" and heard("cannot be set aside") and not differs(before, new) and again(kind),
            "SM: a half that cannot be set aside whole leaves the new folder as it was: " .. kind)
    end
    -- every file is built and DONE stands, but their list cannot be deleted; the next start is cut short
    local bad = 0
    for i = 1, 120, 7 do
        fresh(); deny["delete:" .. JOIN] = true
        assert(not boot() and S.off == "migration" and new[DONE])
        cut = i; g.pcall(boot)
        if not again("leftovers " .. i) then bad = bad + 1 end
    end
    check(bad == 0, "SM: a finished join whose list could not be deleted is made again, never trusted half made")
    fresh(); for n = 1, 40 do deny["delete:" .. HALVES .. "half-" .. n .. ".json"] = true end
    check(boot() and new[DONE] and not new[JOIN] and not differs(whole, tidy()) and has(new, "MinidoracatEconomy/migration-merge"), "SM: halves that cannot be deleted are in nobody's way")
    check(again("leftover halves"), "SM: and go at the next start")
end
do      -- the owner sets the pause marker while files are being joined
    fresh()
    local output, n = getFileOutput, 0
    getFileOutput = function(p) n = n + 1; if n == 12 then switched = true end return output(p) end
    local up = boot()
    getFileOutput = output
    check(not up and S.off == "switch" and again("pause"), "SM: a pause marker stops the joining and is the reason given; it goes on once the marker is gone")
end
do      -- the old folder changes or goes away between two starts
    local function half(edit)
        fresh(); if edit then edit() end; boot()
        fresh(); if edit then edit() end; cut = carried - 40; g.pcall(boot); cut = nil
        return new[JOIN] and not new[DONE]
    end
    assert(half()); local kept = old; old = {}
    local frozen = copyOf(new)
    check(not boot() and S.off == "unfinished" and not differs(frozen, new), "SM: a joining cut short waits for the old folder")
    old = kept
    check(again("old folder back"), "SM: and goes on when it is back")
    assert(half()); old[R .. "receipts/bob/202612.json"] = f(event(E1, 6)); frozen = copyOf(new)
    check(not boot() and S.off == "migration" and heard("is not the file the joining began with") and not differs(frozen, new), "SM: an old file that lost rows meanwhile stops before anything is deleted")
    assert(half()); frozen = copyOf(new)
    old[R .. "identity/bindings.json"] = f(bind("bob", E1 + 1), bind("zoe", E2))
    check(not boot() and S.off == "migration" and heard("is not the file the joining began with") and not differs(frozen, new), "SM: another copy of the old folder does not stand in for it, even with as many rows")
    assert(half()); frozen = copyOf(new); world(E4 + 5)
    check(not boot() and S.off == "files" and not differs(frozen, new), "SM: nor does another world's save finish the joining")
    root.meta.realmId, root.meta.epoch = "realm-2", str(E4)
    check(not boot() and S.off == "migration" and heard("another world") and not differs(frozen, new) and again("world back"), "SM: not even one with the same starts; this world's own does")
    -- as long as it was, but not the same
    local function other(tree, path) tree[path] = string.gsub(tree[path], "%d", function(d) return d == "9" and "8" or "9" end, 1) end
    for name, edit in pairs({
        ["an old file joined with a new one"] = function() other(old, R .. "receipts/bob/202612.json") end,
        ["the old starts"] = function() other(old, R .. "epochs.json") end,
        ["a new half"] = function() for i = 1, 40 do if new[HALVES .. "half-" .. i .. ".json"] then return other(new, HALVES .. "half-" .. i .. ".json") end end end,
        ["the new heartbeat"] = function() other(new, R .. "heartbeat.json") end,
    }) do
        assert(half()); edit(); frozen = copyOf(new)
        check(not boot() and S.off == "migration" and (heard("not the file the joining began with") or heard("not as it was when the joining began") or heard("is not whole"))
            and not differs(frozen, new), "SM: " .. name .. " of the same length, with another content, does not stand in for it")
    end
    -- so does a new file that nothing is built from, although names, paid slots or auctions hang on it
    for _, name in ipairs({ "identity/bindings.json", "entitlements-journal.json", "wanted-memos.json", "heartbeat.json" }) do
        for _, alike in ipairs({ true, false }) do
            local p, edit = R .. name, nil
            edit = function() old[p] = alike and new[p] or nil; whole[p] = new[p] end
            if name ~= "heartbeat.json" or not alike then
                assert(half(edit)); local was = new[p]; other(new, p); frozen = copyOf(new)
                local up = boot()
                local text = up and "it started" or not heard("is not the file the joining began with") and "not said" or differs(frozen, new)
                new[p] = was
                check(not text and again(name), "SM: " .. name .. (alike and " that is the same in both folders" or " that only the new folder has") .. " is looked at again before a joining goes on" .. (text and " [" .. text .. "]" or ""))
            end
        end
    end
    -- gone from the new folder it reads as the 42.22 one, row for row, and after the joining as no file at all
    for _, name in ipairs({ "identity/bindings.json", "entitlements-journal.json", "wanted-memos.json", "heartbeat.json" }) do
        local p = R .. name
        assert(half(function() old[p] = new[p]; whole[p] = new[p] end)); local was = new[p]; new[p] = nil
        frozen = copyOf(new); local up = boot(); local same = not differs(frozen, new); new[p] = was
        check(not up and same and heard("is not the file the joining began with") and again(name), "SM: " .. name .. " is missed when it is gone before a joining goes on")
    end
    assert(half()); root.meta.history = { { epoch = str(E2), loadedSeq = 1 }, { epoch = str(E3 + 7), loadedSeq = 1 } }; frozen = copyOf(new)
    check(not boot() and S.off == "migration" and heard("remembers a start") and not differs(frozen, new), "SM: nor does a save of another copy of this server finish the joining")
    root.meta.history = nil
    check(again("own save back"), "SM: its own save does")
    assert(half()); local alice = old[R .. "receipts/alice/202612.json"]; old[R .. "receipts/alice/202612.json"] = alice .. alice
    check(not boot() and S.off == "migration" and heard("not the one the joining began with"), "SM: a file only the old folder has stops it when it has grown")
    old[R .. "receipts/alice/202612.json"] = alice
    check(again("alice back"), "SM: and once that is back as it was, everything is whole")
    -- the list is there and complete, but the engine never says so
    assert(half()); frozen = copyOf(new); lie = { "new", JOIN, 1, 999 }
    check(not boot() and S.off == "unknown" and not differs(frozen, new) and again("hidden list"), "SM: a list that cannot be found but can be opened keeps its halves")
    assert(half()); frozen = copyOf(new); lie = { "new", JOIN, 1, 2 }; deny["read:" .. JOIN] = true
    check(not boot() and not differs(frozen, new) and again("found again"), "SM: so does one that is found only when it is about to be cleared away")
    assert(half()); new[R .. "inbox/dep-1.json"] = f("{}"); frozen = copyOf(new)
    check(not boot() and S.off == "companion" and not differs(frozen, new), "SM: an order that came in meanwhile stops it")
    assert(half())
    for i = 1, 40 do if new[HALVES .. "half-" .. i .. ".json"] then new[HALVES .. "half-" .. i .. ".json"] = nil; break end end
    frozen = copyOf(new)
    check(not boot() and S.off == "migration" and heard("is not whole") and not differs(frozen, new), "SM: a half that is gone stops before anything is deleted")
    assert(half())
    for i = 1, 40 do if new[HALVES .. "half-" .. i .. ".json"] then new[HALVES .. "half-" .. i .. ".json"] = string.sub(new[HALVES .. "half-" .. i .. ".json"], 1, -3); break end end
    frozen = copyOf(new)
    check(not boot() and S.off == "migration" and heard("is not whole") and not differs(frozen, new), "SM: a half that is not what was set aside stops before anything is deleted")
end

-- ===== the power goes at every change of the disk, and once more at the next start =====
do
    fresh(); assert(boot()); local total, bad, twice = carried, 0, 0
    for i = 1, total do
        fresh(); cut = i
        if g.pcall(boot) or not again("cut " .. i) then bad = bad + 1 end
        fresh(); cut = i; g.pcall(boot)
        world(E4); cut = 1 + i * 7 % 150
        if not g.pcall(boot) then twice = twice + 1 end
        if not again("cut " .. i .. " and again") then bad = bad + 1 end
    end
    io.write("  crash points tried: ", total, ", of them cut twice: ", twice, "\n")
    check(total > 140 and twice > 80 and bad == 0, "SM: a power cut at any change of the disk, or at two, ends in the same tree at the next start")
end

-- ===== the joined records are in use =====
do
    fresh(); assert(boot())
    local names, bad, tried = EC.Identity, 0, 0
    for _, kind in ipairs({ "read old", "exists new", "exists old", "read", "read short" }) do for n = 1, 99 do
        root.identity = nil; fault, hit = { kind, n }, false
        names.init(root)
        fault = nil
        if not hit then break end
        tried = tried + 1
        -- all of it was read, or nobody is let in
        if names.settlementReady("bob") and names.account("ghost") ~= nil or names.account("bob") == "bob" and names.account("carol") ~= "carol" then bad = bad + 1 end
    end end
    -- no more does a file that is there read as an empty one, or Economy stop for good over one wrong answer
    for _, name in ipairs({ "epochs.json", "entitlements-journal.json", "identity/bindings.json" }) do for _, kind in ipairs({ "read old", "exists new", "read", "read short" }) do for n = 1, 99 do
        fault, hit = { kind, n }, false
        local got = EC.Storage.read(R .. name, 100000)
        fault = nil
        if not hit then break end
        tried = tried + 1
        if got and differs({ table.concat(got, "\n") .. "\n" }, { new[R .. name] }) then bad = bad + 1 end
    end end end
    -- nor is the size of the 42.22 file taken for the one of the joined file
    for _, kind in ipairs({ "input old", "input", "skip", "last byte", "exists old" }) do for n = 1, 9 do
        fault, hit = { kind, n }, false
        local size = EC.Storage.terminatedSize(R .. "epochs.json")
        fault = nil
        if not hit then break end
        tried = tried + 1
        if size ~= nil and size ~= #new[R .. "epochs.json"] then bad = bad + 1; io.write("  size ", kind, " ", n, ": ", tostring(size), "\n") end
    end end
    fault = { "exists new", 1 }; if not EC.Storage.ready() then bad = bad + 1 end
    fault = nil
    check(tried > 20 and bad == 0, "SM: an engine that opens the 42.22 file instead of the joined one frees no reserved name: " .. tried .. " tried, " .. bad .. " bad")
    local opened, reader, _, why = 0, getFileReader, nil, nil
    getFileReader = function(p) opened = opened + 1; return reader(p) end
    _, why = EC.Storage.read(R .. "epochs.json", 1); local twice = opened
    local whole2, long = EC.Storage.read(R .. "epochs.json", 1000); getFileReader = reader
    check(why == "long" and twice == 2 and whole2 and not long, "SM: a file with more rows than asked for says so, and is not read to its end")
    -- a file no list knew, brought over before its first append
    local ghost, NOTE = R .. "receipts/ghost/202612.json", R .. "migration-late.json"
    old[ghost] = f("o1", "o2"); new[ghost] = f("o1", "o2", "n1"); lie = { "new", ghost, 1, 2 }; deny["input:" .. ghost] = true
    check(not EC.Storage.adopt(ghost) and new[ghost] == f("o1", "o2", "n1"), "SM: a file that only looks missing is not taken for a stump")
    check(EC.Storage.ready() and not new[NOTE], "SM: and Economy goes on")
    lie, deny = {}, {}; world(E4); boot()
    check(new[ghost] == f("o1", "o2", "n1") and not new[NOTE], "SM: nor at the next start")
    for name, case in pairs({
        ["a stump goes"] = { "o1\no", nil, true }, ["one cut at a row's end goes"] = { "o1\n", nil, true }, ["a whole copy may go"] = { "o1\no2\n", nil, true },
        ["one with rows added since stays"] = { "o1\no2\nn1\n", "o1\no2\nn1\n", true }, ["one that is no copy stops the start"] = { "x1\n", "x1\n", false },
    }) do
        new[ghost], new[NOTE] = case[1], f(ghost, "end"); world(E4)
        check((boot() ~= nil) == case[3] and new[ghost] == case[2] and (new[NOTE] == nil) == case[3], "SM: a late copy with its note still there: " .. name)
        new[NOTE] = nil
    end
    new[ghost], new[NOTE], lie = "o1\no", f(ghost, "end"), { "new", NOTE, 1 }; world(E4)
    check(not boot() or not new[ghost], "SM: a note that is overlooked once does not leave its stump behind")
end

-- ===== the old folder was taken away before it could be joined =====
fresh(); old = {}
check(boot() and heard("WARNING: the records from before 42.23") and heard("put that folder back"), "SM: a server that lost its 42.22 records keeps running and the log says what is missing")
fresh(); old = {}; new = {}; world(nil)
check(boot() and not heard("WARNING"), "SM: a new server is told nothing of the kind")
do
    local tail = {}
    for i = 1, 31 do tail[i] = row(E1 + i * 1000, 30 + i) end
    local function trimmed()
        fresh(); old = {}; new[R .. "epochs.json"] = f((table.unpack or unpack)(tail)); world(E1 + 31000)
        new[R .. "identity/bindings.json"] = f(bind("carol", E1 + 31001))
    end
    trimmed()
    check(boot() and heard("WARNING"), "SM: so is one whose epochs.json was trimmed at the split")
    trimmed(); new[R .. "events-" .. EC.dayKey(E1 + 1000) .. ".json"] = f(event(E1 + 1000, 1))
    check(boot() and not heard("WARNING"), "SM: a server that has the events of the first start it lists is told nothing")
    trimmed(); new[R .. "identity/bindings.json"] = f(bind("bob", E1))
    check(boot() and not heard("WARNING"), "SM: nor is one that only threw old event files away")
end
do      -- one wrong answer at the first look of all does not pass the two folders for something else
    local bad, tried = {}, 0
    for _, kind in ipairs({ "exists old", "exists new" }) do for n = 1, 60 do
        fresh(); assert(loadfile(storageFile))()
        fault, hit = { kind, n }, false
        local state = EC.Storage.state()
        fault = nil
        if not hit then break end
        tried = tried + 1
        if state ~= "both" and state ~= "unknown" then bad[#bad + 1] = kind .. " " .. n .. ": " .. state end
    end end
    check(tried > 3 and #bad == 0, "SM: one wrong answer at the first look does not make two halves anything else: " .. tried .. " tried" .. (#bad > 0 and " [" .. table.concat(bad, ", ") .. "]" or ""))
end
-- ===== before the world is up =====
fresh(); assert(loadfile(storageFile))(); S.AUTHORITY, S.off = true, nil
check(EC.Storage.state() == "both" and not EC.Storage.ready() and EC.Storage.write(R .. "x.json", { "1" }) == false and not new[R .. "x.json"],
    "SM: until the world is up nothing is written")

EC.log = log
for name, was in pairs(g) do _G[name] = was end
for k in pairs(root) do root[k] = nil end
root.meta = { epoch = "2", seq = 7, schemaVersion = 1 }
S.AUTHORITY, S.off = true, nil
assert(loadfile(storageFile))()
