-- The pause marker in a running server, on a disk that keeps every byte: what is written, what waits for the
-- restart, and what the next start makes of it. Every test pauses with the marker and restarts for real.
local H = ...
local check = H.check
local EC = MinidoracatEconomy
local S, L, X = EC.Server, EC.Ledger, EC.Export
local base = getMyDocumentFolder()
local ROOT = "MinidoracatEconomy/"
local NEWP, OLDP = base .. "/mod_storage/minidoracateconomyfor42/", base .. "/Lua/"

local REPLACED = { "fileExists", "cacheFileExists", "getFileWriter", "getFileReader", "getFileInput", "getModStorage",
    "listFilesInZomboidLuaDirectory", "lineSeparator" }
local kept = {}
for _, name in ipairs(REPLACED) do kept[name] = _G[name] end
local plainLog = EC.log

-- ===== the disk =====
-- disk: the new folder, path -> bytes. old: the 42.22 one. EOL: what writeln ends a row with on this host.
local disk, old, marker, broken, EOL, order = {}, {}, false, false, "\n", {}
local function under(tree, path)
    if tree[path] then return true end
    for p in pairs(tree) do if string.sub(p, 1, #path + 1) == path .. "/" then return true end end
    return false
end
function fileExists(path)
    if broken then error("the disk does not answer") end
    if path == base .. "/MinidoracatEconomy.switch" then return marker end
    if string.sub(path, 1, #NEWP) == NEWP then return under(disk, string.sub(path, #NEWP + 1)) end
    if string.sub(path, 1, #OLDP) == OLDP then return under(old, string.sub(path, #OLDP + 1)) end
    return false
end
function lineSeparator() return EOL end
-- the engine answers with the 42.22 file where the new folder has none
local function bytesOf(path) return disk[path] or old[path] end
function cacheFileExists(path) return bytesOf(path) ~= nil end
function getFileWriter(path, _, append)
    disk[path] = append and disk[path] or ""
    order[#order + 1] = path
    return { write = function(_, s) disk[path] = disk[path] .. s end,
        writeln = function(_, s) disk[path] = disk[path] .. s .. EOL end, close = function() end }
end
function getFileReader(path)
    local text, at = bytesOf(path), 1
    if not text then return nil end
    return { close = function() end, readLine = function()
        if at > #text then return nil end
        local stop = string.find(text, "\n", at, true) or #text + 1
        local row = string.gsub(string.sub(text, at, stop - 1), "\r$", "")
        at = stop + 1
        return row
    end }
end
function getFileInput(path)
    local text, at = bytesOf(path), 0
    if not text then return nil end
    return { available = function() return #text end, skipBytes = function(_, n) at = at + n; return n end,
        read = function() at = at + 1; return string.byte(text, at) or -1 end, close = function() end }
end
local function listing(folder)
    local out = {}
    for _, tree in ipairs({ disk, old }) do
        for path in pairs(tree) do
            local name = string.sub(path, 1, #folder + 1) == folder .. "/" and string.sub(path, #folder + 2)
            if name and not string.find(name, "/", 1, true) then out[#out + 1] = name end
        end
    end
    table.sort(out)
    return { size = function() return #out end, get = function(_, i) return out[i + 1] end }
end
listFilesInZomboidLuaDirectory = listing
function getModStorage() return { list = function(_, folder) return listing(folder) end } end

-- ===== the server =====
local logged = {}
EC.log = function(text) logged[#logged + 1] = text end
local function heard(text)
    for _, line in ipairs(logged) do if string.find(line, text, 1, true) then return true end end
    return false
end
local function deep(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, value in pairs(v) do out[k] = deep(value) end
    return out
end
local function world() return H.store()[EC.MODDATA_KEY] end
-- The next start of the server from the world it saved: `from`, or what it holds now.
local function start(from)
    H.store()[EC.MODDATA_KEY] = deep(from or world())
    marker = false
    S.AUTHORITY, S.off = true, nil
    H.setNow(H.now() + 60000)
    H.fire("OnServerStarted")
    return S.off == nil
end
local function tick(ms) H.setNow(H.now() + (ms or 50)); H.fire("OnTickEvenPaused") end
local function fresh()
    disk, old, EOL, order, logged = {}, {}, "\n", {}, {}
    H.setOnline({})
    assert(start({}), S.off)
    tick()
end
local paid = 0
local function pay(name, amount)
    paid = paid + 1
    return assert(L.credit(name, "survivor", amount or 1, "SYSTEM_MINT", { requestId = "halt-" .. paid, reasonCode = "test" }).txId)
end
-- Rows on disk that name this text, and the files they stand in. A row counts once per time it is there.
local function rows(text)
    local n, where = 0, {}
    for path, bytes in pairs(disk) do
        for row in string.gmatch(bytes, "[^\r\n]+") do
            if string.find(row, text, 1, true) then n = n + 1; where[path] = (where[path] or 0) + 1 end
        end
    end
    return n, where
end
local function txRows(list)
    local least, most
    for _, tx in ipairs(list) do
        local n = rows('"txId":"' .. tx .. '"')
        least, most = math.min(least or n, n), math.max(most or n, n)
    end
    return least, most
end
local function count(tree) local n = 0; for _ in pairs(tree) do n = n + 1 end; return n end

-- ===== what is still in memory when the marker goes up =====
do
    fresh()
    local one = pay("alice", 5); tick()
    local each = rows('"txId":"' .. one .. '"')
    local txs = { pay("alice", 100), pay("bob", 200), pay("carol", 300) }
    local waiting = X.queuedLines()
    marker = true; tick(); tick()
    local least, most = txRows(txs)
    check(S.off == "switch" and waiting > 0 and X.queuedLines() == 0 and least == each and most == each,
        "HU: the records of what was paid when the pause marker goes up are written like any other")
    check(heard("the " .. waiting .. " record lines still in memory are written"), "HU: the console says that they are, and how many")
    for _ = 1, 3 do assert(start()); tick(); tick() end
    least, most = txRows(txs)
    check(least == each and most == each and L.getBalance("carol", "survivor").available == 300,
        "HU: three more starts write none of them again")
end
do
    fresh()
    local txs = {}
    for i = 1, 400 do txs[i] = pay("u" .. i % 7, i) end
    local queued = X.queuedLines()
    tick(); marker = true; tick()
    local least, most = txRows(txs)
    local ordered, last = true, 0
    for path, bytes in pairs(disk) do
        if string.find(path, "/events-", 1, true) then
            last = 0
            for seq in string.gmatch(bytes, '"requestId":"halt%-(%d+)"') do ordered = ordered and tonumber(seq) > last; last = tonumber(seq) end
        end
    end
    check(queued > 10 * X.MAX_LINES_PER_TICK and X.queuedLines() == 0 and least == 2 and most == 2 and ordered and last == paid,
        "HU: many ticks' worth of records is written at once, each one once and in order")
end
for _, case in ipairs({
    { "is gone", function() disk = {} end },
    { "is gone and the 42.22 one is still there", function() old = disk; disk = {} end },
    { "is another server's", function() disk = { [ROOT .. "epochs.json"] = '{"epoch":"1700000000000","n":1}\n' } end },
    { "is that of a server that started in the same millisecond", function()
        disk = { [ROOT .. "epochs.json"] = '{"epoch":"' .. world().meta.epoch .. '","n":1,"realm":"realm-1700000000000"}\n' }
    end },
}) do
    fresh(); pay("alice", 1)
    local waiting = X.queuedLines()
    marker = true; case[2]()
    local before = deep(disk)
    tick(); tick()
    local same = count(before) == count(disk)
    for path, bytes in pairs(before) do same = same and disk[path] == bytes end
    check(S.off == "switch" and same and X.queuedLines() == waiting and heard(waiting .. " of the " .. waiting .. " record lines still in memory could not be written"),
        "HU: with the marker the folder " .. case[1] .. ": nothing is made in it, and the console says so")
end
do
    fresh(); pay("alice", 1)
    local waiting = X.queuedLines()
    broken, order = true, {}
    tick(); tick()
    broken = false
    check(S.off == "unknown" and #order == 0 and X.queuedLines() == waiting,
        "HU: off because the disk does not answer, not for the marker: nothing is written")
end

-- ===== work under way when the marker goes up =====
do
    fresh()
    marker = true
    local tx = pay("alice", 5)
    tick()
    local after = L.credit("alice", "survivor", 5, "SYSTEM_MINT", { requestId = "halt-late", reasonCode = "test" })
    check(rows('"txId":"' .. tx .. '"') == 2 and after.error == "not_ready" and L.getBalance("alice", "survivor").available == 5,
        "HU: a payment under way when the pause marker goes up is made and recorded, the next one refused")
    marker = false; tick()
    check(S.off == "switch" and not S.nextWork(), "HU: and Economy stays off when the marker is taken away without a restart")
end
do
    local F, path = EC.Storage, ROOT .. "small.json"
    fresh(); assert(F.commit(path, { "one" }, 9))
    local writer = getFileWriter
    getFileWriter = function(...) marker = true; return writer(...) end
    local done = F.commit(path, { "two" }, 9)
    getFileWriter = writer
    check(done and disk[path] == "two\n" and disk[path .. ".pending.json"] == "" and F.state() == "switch",
        "HU: a file being replaced when the pause marker goes up is replaced whole")
    disk = { [ROOT .. "epochs.json"] = '{"epoch":"1700000000000","n":1}\n' }; order = {}
    check(not F.commit(path, { "three" }, 9) and not F.write(path, { "three" }) and #order == 0,
        "HU: but nothing is written once another server's folder has taken the place of this one's")
    fresh(); assert(F.commit(path, { "one" }, 9))
    local size, write = F.terminatedSize, F.write
    F.terminatedSize = function(p) disk[p] = ""; return size(p) end
    F.write = function(p, ...) if p == path then return false end return write(p, ...) end
    done = F.commit(path, { "two" }, 9, true)
    F.terminatedSize, F.write = size, write
    check(not done and disk[path .. ".pending.json"] == "previous-lines=1\none\n",
        "HU: the rows of a file that somebody else empties while one is added stay in the note beside it")
    fresh(); marker = true; tick()
    order = {}
    check(not F.write(path, { "four" }) and #order == 0, "HU: nor once Economy is off")
end

-- ===== rows and days =====
for _, case in ipairs({
    { "none, LF host", '{"old":1}', "\n", '{"old":1}\n<row>\n<row>\n' },
    { "none, CRLF host", '{"old":1}', "\r\n", '{"old":1}\n<row>\r\n<row>\r\n' },
    { "a CR without its LF", '{"old":1}\r', "\r\n", '{"old":1}\r\n<row>\r\n<row>\r\n' },
    { "a row cut in half", '{"old":1}\n{"ol', "\n", '{"old":1}\n{"ol\n<row>\n<row>\n' },
    { "whole", '{"old":1}\n', "\n", '{"old":1}\n<row>\n<row>\n' },
    { "an empty file", "", "\n", "<row>\n<row>\n" },
}) do
    fresh(); EOL = case[3]
    local path = X.receiptsPath("dave", H.now())
    disk[path] = case[2]
    pay("dave", 7); tick(); pay("dave", 8); tick()
    check(string.gsub(disk[path], '{"[^\r\n]-"txId"[^\r\n]*}', "<row>") == case[4],
        "HU: the first row a start adds to a file stands on its own line, no empty one before it (last row ends with: " .. case[1] .. ")")
end
local DAY = 86400000
-- Just before midnight, with more of the old day queued than one tick writes and some of the new one.
local function midnight(rowsOfDay)
    fresh()
    H.setNow(H.now() - H.now() % DAY + DAY - 200); H.fire("OnTickEvenPaused")
    local before = X.eventsPath(H.now())
    for i = 1, rowsOfDay do X.enqueue(before, '{"type":"old","i":' .. i .. '}') end
    H.setNow(H.now() + 400)
    local after = X.eventsPath(H.now())
    for i = 1, 3 do X.enqueue(after, '{"type":"new","i":' .. i .. '}') end
    order = {}
    return before, after
end
local function inOrder(before, after)
    local firstNew, lastOld
    for i, path in ipairs(order) do
        if path == after then firstNew = firstNew or i elseif path == before then lastOld = i end
    end
    return firstNew ~= nil and lastOld ~= nil and lastOld < firstNew
end
do
    local before, after = midnight(130)
    for _ = 1, 8 do tick() end
    check(X.queuedLines() == 0 and inOrder(before, after) and rows('"type":"old"') == 130 and rows('"type":"new"') == 3,
        "HU: at midnight the new day's file waits until the last row of the old day is written")
    before, after = midnight(130)
    tick(); marker = true; tick(); tick()
    check(S.off == "switch" and X.queuedLines() == 0 and inOrder(before, after) and rows('"type":"old"') == 130 and rows('"type":"new"') == 3,
        "HU: so it does when the pause marker goes up at midnight")
end
do
    fresh()
    local cut, today = X.eventsPath(H.now()), X.eventsPath(H.now() + DAY)
    disk[cut] = disk[cut] .. '{"type":"half'
    local expected = disk[cut] .. "\n"
    local whole, empty = ROOT .. "events-20200101.json", ROOT .. "events-20200102.json"
    disk[whole], disk[empty] = "{}\n", ""
    H.setNow(H.now() + DAY - 60000); assert(start()); tick()
    check(disk[cut] == expected and disk[today] ~= nil, "HU: a start on the next day ends the last row a crash cut off the day before")
    check(disk[whole] == "{}\n" and disk[empty] == "", "HU: and leaves past days that end well and empty ones alone")
end
do      -- a file whose end cannot be read, with and without the pause marker
    local input, F = getFileInput, EC.Storage
    fresh()
    check(F.terminatedSize(ROOT .. "none.json") == 0, "HU: a file that is not there yet has no end to look at")
    -- two files of one name, both without a last line end: the engine answers with the other one once
    disk[ROOT .. "two.json"], old[ROOT .. "two.json"] = '{"new":1000}', '{}'
    local input, first = getFileInput, true
    getFileInput = function(p)
        if not first then return input(p) end
        first = false
        local mine = disk[p]; disk[p] = nil
        local other = input(p); disk[p] = mine
        return other
    end
    local mixed = { F.terminatedSize(ROOT .. "two.json") }
    getFileInput = input
    local told, size = F.terminatedSize(ROOT .. "two.json")
    check(#mixed == 0 and told == false and size == 12, "HU: the size of a file is not taken from the one of that name in the 42.22 folder")
    old = {}
    -- as in the game: a string counts UTF-16 units there, string.byte gives one
    local byte, runtime = string.byte, utf8
    local function takes(...)
        local units = { ... }
        utf8, string.byte = nil, function(_, i) return units[i] end
        local n = F.rowBytes(string.rep("\200", #units))
        utf8, string.byte = runtime, byte
        return n - 1
    end
    check(takes(65, 28450, 233) == 6 and takes(55357, 56832, 65) == 5 and takes(55357, 65) == 2 and takes(56832) == 1 and F.rowBytes("ab") == 3,
        "HU: a row is counted in the bytes it takes in the file")
    for _, blind in ipairs({ function() return nil end, function(...)
        local i = input(...); i.skipBytes = function() return 0 end; return i
    end }) do
        fresh()
        local path = X.receiptsPath("dave", H.now())
        disk[path] = '{"old":1}'
        getFileInput = function(p) if p == path then return blind(p) end return input(p) end
        local tx = pay("dave", 7); tick(); tick()
        local kept, events = disk[path] == '{"old":1}' and heard("the end of " .. path .. " cannot be read"), rows('"txId":"' .. tx .. '"')
        getFileInput = input; tick()
        check(kept and events == 1 and rows('"txId":"' .. tx .. '"') == 2 and string.sub(disk[path], 1, 11) == '{"old":1}\n{',
            "HU: while the end of a file cannot be read its new rows wait, the other files go on")
    end
    fresh()
    local path = X.receiptsPath("dave", H.now())
    disk[path] = '{"old":1}'
    getFileInput = function(p) if p == path then return nil end return input(p) end
    pay("dave", 7)
    local waiting = X.queuedLines()
    marker = true; tick()
    getFileInput = input
    check(disk[path] == '{"old":1}' and heard("1 of the " .. waiting .. " record lines still in memory could not be written"),
        "HU: and are named as not written when Economy goes off")
end
do      -- the last rows go to several files
    fresh(); pay("alice", 1); pay("bob", 2)
    local waiting, writer, n, epochs = X.queuedLines(), getFileWriter, 0, nil
    marker = true
    getFileWriter = function(...)
        local w = writer(...)
        local close = w.close
        w.close = function() close(); n = n + 1; disk = { [ROOT .. "epochs.json"] = '{"epoch":"1700000000000","n":1}\n' } end
        return w
    end
    tick()
    getFileWriter = writer
    check(n == 1 and count(disk) == 1 and heard(" of the " .. waiting .. " record lines still in memory could not be written"),
        "HU: a folder taken away between two of the last files gets none of the rest")
    fresh(); pay("alice", 1)
    waiting = X.queuedLines()
    getFileWriter = function() return { write = function() end, writeln = function() end, close = function() end } end
    marker = true; tick()
    getFileWriter = writer
    check(heard(waiting .. " of the " .. waiting .. " record lines still in memory could not be written"), "HU: rows a full disk swallowed are not called written")
end
do      -- a full disk takes a part of what is written, and nobody says so
    local writer = getFileWriter
    -- of the next write to `path` only what `cut` leaves of it arrives
    local function short(path, cut)
        getFileWriter = function(p, ...)
            local w = writer(p, ...)
            if p ~= path then return w end
            local had = disk[p]
            w.close = function() disk[p] = had .. cut(string.sub(disk[p], #had + 1)); getFileWriter = writer end
            return w
        end
    end
    local function failed(path) return X.readFence({ path }).failed == true end
    fresh()
    local path = X.receiptsPath("dave", H.now())
    pay("dave", 7); tick()
    local first = disk[path]
    short(path, function(new) return string.sub(new, 1, 20) end)
    pay("dave", 8); tick()
    local told, tx = failed(path), pay("dave", 9)
    tick()
    local tail = string.sub(disk[path], #first + 22)
    check(string.sub(disk[path], #first + 21, #first + 21) == "\n" and EC.jsonDecode(string.gsub(tail, "\n$", "")).txId == tx,
        "HU: after a row the disk took half of, the next one stands on its own line in the same run too")
    check(told, "HU: and that the file misses something is known")
    fresh(); EOL = "\r\n"
    X.enqueue(path, "{}"); tick()
    for _ = 1, 9 do X.enqueue(path, "{}") end
    short(path, function(new) return string.sub(new, 1, -5) end)
    tick()
    check(failed(path) and disk[path] == string.rep("{}\r\n", 9), "HU: a short row the disk did not take is missed behind rows that take more bytes than they have characters")
    for _, case in ipairs({
        { "the first of two rows", "", function(new) return string.match(new, "^[^\n]*\n") end },
        { "the line end of an old row", '{"old":1}', function() return "\n" end },
    }) do
        fresh()
        disk[path] = case[2]
        pay("dave", 7); pay("dave", 8)
        short(path, case[3])
        local waiting = X.queuedLines()
        marker = true; tick()
        check(failed(path) and heard("2 of the " .. waiting .. " record lines still in memory could not be written"), "HU: rows of which only " .. case[1] .. " arrived are not called written")
    end
end
do      -- days that wait on each other
    local F = EC.Storage
    local adopt, writable = F.adopt, F.writable
    local function days(...)
        fresh(); order = {}
        local paths = {}
        for i, d in ipairs({ ... }) do paths[d] = X.eventsPath(H.now() + d * DAY); X.enqueue(paths[d], '{"type":"day","i":' .. i .. '}') end
        return paths
    end
    local p = days(2, 1, 3)
    tick(); tick(); tick()
    check(order[1] == p[1] and order[2] == p[2] and order[3] == p[3] and X.queuedLines() == 0, "HU: three days in the queue are written in their order")
    p = days(2, 1)
    F.adopt = function(path) return path ~= p[1] end
    marker = true; tick()
    F.adopt = adopt
    check(rows('"type":"day"') == 1 and order[#order] == p[2] and heard("1 of the "), "HU: a past day that cannot be written at all does not keep the next one from being written last")
    local before, after = midnight(10)
    local asked = 0
    F.writable = function() asked = asked + 1; return asked > 1 and writable() end
    tick(); tick()
    F.writable = writable
    check(asked > 1 and X.queuedLines() == 0 and inOrder(before, after), "HU: the disk that does not answer for a moment at midnight does not turn the days around")
    local input = getFileInput
    before, after = midnight(10)
    getFileInput = function(path) if path == before then return nil end return input(path) end
    tick(); tick()
    local none = #order == 0 or order[1] ~= after and not inOrder(before, after)
    getFileInput = input
    tick(); tick()
    check(none and X.queuedLines() == 0 and inOrder(before, after), "HU: nor does the end of the old day's file that cannot be read for a moment")
    -- many files whose end cannot be read, and one that can
    fresh()
    local looked, most, last = 0, 0, ROOT .. "receipts/z/209912.json"
    for i = 1, 3 * X.MAX_LINES_PER_TICK do
        local path = ROOT .. "receipts/u" .. i .. "/209912.json"
        disk[path] = "{}\n"
        X.enqueue(path, "{}")
    end
    X.enqueue(last, "{}")
    getFileInput = function(path) if string.find(path, "/receipts/u", 1, true) then return nil end return input(path) end
    F.adopt = function(path) looked = looked + 1; return adopt(path) end
    for _ = 1, 4 do looked = 0; tick(); most = math.max(most, looked) end
    F.adopt, getFileInput = adopt, input
    check(most <= X.MAX_LINES_PER_TICK and disk[last] == "{}\n" and X.queuedLines() == 3 * X.MAX_LINES_PER_TICK, "HU: files that cannot be written yet cost no tick more than its share, and do not keep the others waiting")
    fresh()
    local near = { ROOT .. "events-1.json", ROOT .. "events-2024.json", ROOT .. "events-202001011.json" }
    for _, path in ipairs(near) do disk[path] = "{" end
    assert(start())
    local same = true
    for _, path in ipairs(near) do same = same and disk[path] == "{" end
    check(same, "HU: a start ends the rows of day files only, not of files with a similar name")
end
do      -- the marker goes up while a start writes its first row
    fresh()
    local writer, path, saved = getFileWriter, ROOT .. "epochs.json", deep(world())
    getFileWriter = function(p, ...) if p == path .. ".pending.json" then marker = true end return writer(p, ...) end
    start(); tick()
    getFileWriter = writer
    check(S.off ~= nil and world().meta.epoch == saved.meta.epoch, "HU: a pause marker that goes up while a start writes its first row stops that start; the world stays as it was")
    local write = EC.Storage.write
    for _, case in ipairs({ { "another folder" }, { "a folder with the same start of another world" }, { "a folder whose first row is cut short, at the first start of a world,", true },
        { "a folder that holds only a first row another start had not finished", true, true },
        { "the same from an earlier release", true, true, "previous-lines=0\n" } }) do
        fresh()
        local other = '{"epoch":"1700000000000","n":1}\n'
        if string.find(case[1], "same start", 1, true) then other = EC.jsonEncode({ epoch = world().meta.epoch, n = 1, realm = "realm-2" }) .. "\n" end
        local from, note
        if case[2] then other, from, disk = '{"epoch":"17', {}, {} end
        local put = { [path] = not case[3] and other or nil, [path .. ".pending.json"] = case[4] or case[2] and 'previous-bytes=0\n{"epoch":"1700000000000","loadedSeq":0,"n":1}\n' or other }
        EC.Storage.write = function(p, ...)
            local ok = write(p, ...)
            if p == path .. ".pending.json" and not marker then marker = true; note = disk[p]; disk = deep(put) end
            return ok
        end
        start(from); tick()
        EC.Storage.write = write
        assert(not case[2] or note == "previous-lines=0\n")         -- (what 0.40.0 left there)
        check(S.off ~= nil and count(disk) == count(put) and disk[path] == put[path] and disk[path .. ".pending.json"] == put[path .. ".pending.json"],
            "HU: " .. case[1] .. " put there in the middle of that is left alone")
    end
end

do      -- the folder of the start before is put back right after this start's row was written
    fresh(); assert(start())
    local before, saved, write = deep(disk), deep(world()), EC.Storage.write
    EC.Storage.write = function(p, ...)
        local ok = write(p, ...)
        if p == ROOT .. "epochs.json" and not marker then marker = true; disk = deep(before) end
        return ok
    end
    local up = start(saved); tick()
    EC.Storage.write = write
    check(not up and world().meta.epoch == saved.meta.epoch and start(world()), "HU: a start whose own row is gone again leaves the world to the files that are there")
end

for _, at in ipairs({ ".pending.json", "" }) do
    fresh(); assert(start()); local older = deep(disk)
    older[ROOT .. "epochs.json.pending.json"] = "previous-bytes=9\nits own\n"
    fresh(); assert(start())
    local saved, write = deep(world()), EC.Storage.write
    older[ROOT .. "epochs.json"] = disk[ROOT .. "epochs.json"]
    local put
    EC.Storage.write = function(p, ...)
        local ok = write(p, ...)
        if p == ROOT .. "epochs.json" .. at and not put then put = older; marker = true; disk = deep(older) end
        return ok
    end
    local up = start(saved); tick()
    EC.Storage.write = write
    local same = put ~= nil and not up and count(disk) == count(older)
    for path, text in pairs(older) do same = same and disk[path] == text end
    check(same and world().meta.epoch == saved.meta.epoch, "HU: a start whose row cannot be finished leaves the files as it finds them" .. (at == "" and ", the note beside them too" or ""))
end

-- ===== players with a claimed letter =====
local M, Rc = S.Mailbox, S.Recovery
local function seat(name, hours)
    local p = H.fakePlayer(name)
    p.onlineId, p.hours = 9, hours or 0
    return p
end
local function online(...) H.setOnline({ ... }); tick() end
-- A login with one claimed letter, and the letter's id.
local function claimed(name)
    local p = seat(name, 20)
    online(p)
    local id = M.add(name, { kind = "shop", item = "Base.Bandage", qty = 1 }).id
    assert(M.claim(p, id).ok); tick()
    return p, id
end
local function hello(p) H.setNow(H.now() + 1000); H.fire("OnClientCommand", EC.COMMAND_MODULE, "hello", p, {}); tick() end

-- ===== a character that dies while Economy is off =====
do
    -- the character of a save as it comes in again
    local function back(p)
        local q = seat(p:getUsername(), p.hours)
        q.inventory, q.modData = p.inventory, deep(p.modData)
        return q
    end
    -- a start with the pause marker there: only ECServer.lua is loaded, and `offTick` is all that runs of it
    local function startOff()
        local server, events, listeners = EC.Server, Events, {}
        Events = setmetatable({}, { __index = function(_, name) return { Add = function(fn)
            if name == "OnTickEvenPaused" then listeners[#listeners + 1] = fn end
        end } end })
        EC.Server, marker = nil, true
        local off = assert(loadfile(H.media .. "/server/MinidoracatEconomy/ECServer.lua"))()
        EC.Server, Events = server, events
        assert(off.off == "switch" and not off.AUTHORITY and not off.Recovery)
        return function() H.setNow(H.now() + 50); for _, fn in ipairs(listeners) do fn() end end
    end
    -- What ann holds after a pause in which her character dies, or `lives`.
    local WAYS = {
        ["with a restart into the pause"] = function(q) local offTick = startOff(); H.setOnline({ q }); offTick(); offTick(); return offTick end,
        ["in a server paused before she came"] = function(q) marker = true; tick(); online(q); return tick end,
        ["in a server paused after she came"] = function(q) assert(start()); H.setOnline({ q }); hello(q); marker = true; tick(); tick(); return tick end,
        ["in a server paused as she comes"] = function(q) assert(start()); H.setOnline({ q }); Rc.session(q); marker = true; tick(); tick(); return tick end,
        ["paused after another seat's new character"] = function(q)
            H.fire("OnNewGame", seat("ann")); assert(start())
            q.inventory.items, q.hours = {}, 21; H.setOnline({ q }); hello(q); hello(q)      -- (she had used the thing up)
            marker = true; tick(); tick(); return tick
        end,
    }
    local function pause(way, lives)
        fresh()
        local p = claimed("ann")
        H.setOnline({}); tick()
        local q = back(p)
        local offTick = WAYS[way](q)
        if not lives then
            q.dead = true; offTick()
            q = seat("ann", 3)
        end
        H.setOnline({ q }); offTick()
        for _ = 1, 2 do assert(start()); q = back(q); H.setOnline({ q }); hello(q); hello(q) end
        return q.inventory.count("Base.Bandage"), M.unclaimed("ann")
    end
    for way in pairs(WAYS) do
        local n, waiting = pause(way)
        check(n == 0 and waiting == 0, "HU: a death while Economy is off counts (" .. way .. ")")
        n, waiting = pause(way, true)
        check(n == (string.find(way, "seat") and 0 or 1) and waiting == 0, "HU: who lives through it keeps the things, once (" .. way .. ")")
    end
    do
        fresh()
        local p, id = claimed("ann")
        H.setOnline({}); tick()
        local q = back(p)
        q.dead = true
        local offTick = startOff()
        H.setOnline({ q }); offTick()
        check(world().mailbox.byOwner.ann.entries[id].claimHours == 0, "HU: a character that comes in dead is looked at as well")
    end

    fresh()
    H.clearSent()
    local p, id = claimed("ann")
    local entry, told = M.entryOf("ann", id), nil
    for _, sent in ipairs(H.sent()) do if sent.player == p and sent.command == "mail.mark" then told = sent.args.mark end end
    check(entry.claimMark and p.modData.MinidoracatEconomy.marks[entry.claimMark] and told == entry.claimMark and not p.transmitted,
        "HU: the client learns the mark without being sent the whole table")
    marker = true; tick(); tick()
    local paused = entry.claimHours
    S.settleMarks(p, "ann")
    check(paused == 20 and entry.claimHours == 20, "HU: a mark proves nothing of a claim this very character made since it came in")

    -- whose mark it is: the login that claimed, also in the box of the account it shares, and only a claimed letter's
    local function judged(login, marks, change)
        entry.claimHours, entry.lifeBreak, entry.claimLogin, entry.state = 20, nil, "ann", "claimed"        -- (each time a character that comes in)
        world().identity.merged = {}
        world().mailbox.byOwner.main = nil
        if change then change() end
        local q = seat(login)
        q.modData.MinidoracatEconomy = { marks = marks }
        S.settleMarks(q, login)
        local left = q.modData.MinidoracatEconomy.marks
        return entry.claimHours == 0, type(left) == "table" and count(left)
    end
    local mine = { [entry.claimMark] = true, ["1-1"] = true }
    local own, kept = judged("ann", mine)
    local other, none = judged("bea", mine)
    local forged = judged("ann", { ["1-1"] = true }) or judged("ann", "all") or judged("ann", {})
    check(own and kept == 1 and not other and none == 0 and not forged, "HU: a mark counts for the login that claimed the letter, and marks of no claim are dropped")
    local function shared()
        world().mailbox.byOwner.main, world().mailbox.byOwner.ann = world().mailbox.byOwner.ann, nil
        entry.owner = "main"
    end
    local alone = judged("ann", mine, shared)
    world().mailbox.byOwner.ann, entry.owner = world().mailbox.byOwner.main, "ann"
    local merged = judged("ann", mine, function() shared(); world().identity.merged.ann = { into = "main" } end)
    world().mailbox.byOwner.ann, entry.owner = world().mailbox.byOwner.main, "ann"
    local sibling = judged("ann", mine, function() shared(); world().identity.merged.ann = { into = "main" }; entry.claimLogin = "bea" end)
    check(merged and not alone and not sibling, "HU: so it does in the box of the account the login shares, for its own claims only")
    world().mailbox.byOwner.ann, entry.owner = world().mailbox.byOwner.main, "ann"
    check(not judged("ann", mine, function() entry.state = "unclaimed" end) and not judged("ann", mine, function() entry.lifeBreak = 5 end),
        "HU: a mark changes nothing on a letter that waits, nor on a claim of a life that was cut off")
end

-- ===== a list of work, cut between two =====
-- The marker goes up inside the nth call of owner[name]; the answer puts that function back and gives the calls.
local function during(owner, name, nth)
    local fn, n = owner[name], 0
    owner[name] = function(...) n = n + 1; if n == nth then marker = true end return fn(...) end
    return function() owner[name] = fn; return n end
end
local Ex = S.Exchange
local function deposit(id, points)
    disk[Ex.DIR .. "/" .. id .. ".json"] = EC.jsonEncode({ orderId = id, username = "ann", currency = "cat",
        points = points, amount = points, rateSnapshot = 1, rateVersion = 1 })
end
do      -- `quit` ends the process between two ticks, with the world saved and no event for Lua
    fresh()
    deposit("dep-0", 100)
    local flush, writes = X.flush, 0
    X.flush = function(...) writes = writes + 1; return flush(...) end
    tick(Ex.POLL_MS + 1)
    X.flush = flush
    local tx = (Ex.order("dep-0") or {}).txId
    check(tx and rows('"txId":"' .. tx .. '"') == 3 and X.queuedLines() == 0 and writes == 1,
        "HU: what a tick pays is on the disk when that tick ends, written in one go")

    -- a tick that pays a lot, with records of an earlier payment waiting
    fresh()
    local bob = seat("bob", 1); H.setOnline({ bob }); for _ = 1, 3 do tick() end
    local paid = L.credit("bob", "cat", 30, "SYSTEM_MINT", { kind = "MINT", reasonCode = "CHECKIN_REWARD", requestId = "probe" })
    for i = 1, Ex.FILES_PER_POLL do deposit("dep-" .. i, 100) end
    local before, enqueue, added = X.queuedLines(), X.enqueue, 0
    X.enqueue = function(...) added = added + 1; return enqueue(...) end
    tick(Ex.POLL_MS + 1)
    X.enqueue = enqueue
    check(paid.ok and before == 2 and rows('"txId":"' .. paid.txId .. '"') == 2 and added > X.MAX_LINES_PER_TICK
        and X.queuedLines() == before + added - X.MAX_LINES_PER_TICK,
        "HU: a tick that pays a lot leaves none of the records that waited before it for later, and writes its one share")

    -- one file whose end cannot be read and one that does not open, with rows for both from before the tick and from it
    fresh()
    local input, open, adopt, credit = getFileInput, getFileWriter, EC.Storage.adopt, L.credit
    local blind, shut = ROOT .. "receipts/blind/209912.json", ROOT .. "receipts/shut/209912.json"
    local asked = { [blind] = 0, [shut] = 0 }
    disk[blind] = "{}\n"
    X.enqueue(blind, "{}"); X.enqueue(shut, "{}")
    getFileInput = function(path) if path == blind then return nil end return input(path) end
    getFileWriter = function(path, ...) if path == shut then return nil end return open(path, ...) end
    EC.Storage.adopt = function(path) if asked[path] then asked[path] = asked[path] + 1 end return adopt(path) end
    L.credit = function(...) X.enqueue(blind, "{}"); X.enqueue(shut, "{}"); return credit(...) end
    deposit("dep-0", 100)
    tick(Ex.POLL_MS + 1)
    getFileInput, getFileWriter, EC.Storage.adopt, L.credit = input, open, adopt, credit
    check((Ex.order("dep-0") or {}).txId and asked[blind] == 1 and asked[shut] == 1 and X.queuedLines() == 3,
        "HU: a file that cannot be written is asked once in a tick, however often the tick writes")
end
do
    fresh()
    deposit("dep-1", 100); deposit("dep-2", 200); deposit("dep-3", 300)
    local calls = during(L, "credit", 1)
    tick(Ex.POLL_MS + 1)
    check(S.off == "switch" and X.queuedLines() == 0 and rows('"reasonCode":"') > 0, "HU: records of the tick the pause marker goes up in are on the disk when it ends")
    tick()
    local first = L.getBalance("ann", "cat").available
    local begun, one = calls(), Ex.order("dep-1") or {}
    check(S.off == "switch" and begun == 1 and one.status == "deposited" and not Ex.order("dep-2") and not Ex.order("dep-3") and first == 100,
        "HU: the deposit under way when the pause marker goes up is paid, the next order is not begun")
    for _ = 1, 2 do assert(start()); tick(Ex.POLL_MS + 1); tick() end
    local all, bad = {}, 0
    for i = 1, 3 do
        local o = Ex.order("dep-" .. i)
        if o.status ~= "deposited" or rows('"type":"exchange.deposited"') ~= 3 then bad = bad + 1 end
        all[i] = o.txId
    end
    local least, most = txRows(all)
    check(bad == 0 and least == most and L.getBalance("ann", "cat").available == 600 and rows('"type":"exchange.failed"') == 0,
        "HU: the next start pays the others, each once, and none is called failed")
end
do
    fresh()
    deposit("dep-4", 100)
    local credit = L.credit
    L.credit = function() return { ok = false, error = "not_ready" } end
    tick(Ex.POLL_MS + 1)
    L.credit = credit
    local undecided = Ex.order("dep-4") == nil
    tick(Ex.POLL_MS + 1); tick()
    check(undecided and Ex.order("dep-4").status == "deposited" and L.getBalance("ann", "cat").available == 100,
        "HU: an order the ledger could not take yet stays undecided and is paid at the next look")
end

-- Two letters of one login whose save is older than both claims: it holds neither thing.
local function owed()
    fresh()
    local p, ids = seat("ann", 20), {}
    online(p)
    for i = 1, 2 do ids[i] = M.add("ann", { kind = "shop", item = "Base.Bandage", qty = 1 }).id end
    for i = 1, 2 do assert(M.claim(p, ids[i]).ok); tick() end
    local older = seat("ann", 5)
    assert(start())
    return older, ids
end
do
    local p = owed()
    H.setOnline({ p })
    local calls = during(Rc, "anchorClaim", 1)
    hello(p); hello(p)
    local n, got = calls(), p.inventory.count("Base.Bandage")
    check(S.off == "switch" and n == 2 and got == 2,
        "HU: letters being handed over again when the pause marker goes up are all handed over")
    p.hours = 21        -- played on while Economy was off, past the hours both letters were claimed at
    for _ = 1, 2 do assert(start()); H.setOnline({ p }); hello(p); hello(p) end
    check(p.inventory.count("Base.Bandage") == 2 and M.unclaimed("ann") == 0 and rows('"resolution":"redelivered"') == 2,
        "HU: and the next starts hand over none of them again")
end
do
    local p = owed()
    H.setOnline({ p }); marker = true
    hello(p); hello(p)
    local none = p.inventory.count("Base.Bandage")
    assert(start()); H.setOnline({ p }); hello(p); hello(p)
    check(none == 0 and p.inventory.count("Base.Bandage") == 2, "HU: with the pause marker there first, the next start hands them over")
end

-- Two sales to the shop that the world save forgot while the seller's save kept them.
local function cmd(p, name, args)
    args = args or {}
    args.requestId = args.requestId or name .. H.now()
    H.clearSent(); H.setNow(H.now() + 1000)
    H.fire("OnClientCommand", EC.COMMAND_MODULE, name, p, args)
    for _, sent in ipairs(H.sent()) do if sent.player == p and sent.command == name then return sent.args end end
    return {}
end
local near = S.Terminal.near
S.Terminal.near = function() return true end
local SV = SandboxVars.MinidoracatEconomy
local buyback = { SV.ShopBuybackEnabled, SV.ShopBuybackPerAccountDaily, SV.ShopBuybackServerDaily }
local function sold()
    fresh()
    local boss, p = seat("boss"), seat("ann", 20)
    boss.onlineId, boss.role = 1, "admin"
    SV.ShopBuybackEnabled, SV.ShopBuybackPerAccountDaily, SV.ShopBuybackServerDaily = true, 1000, 1000
    online(boss, p)
    assert(cmd(boss, "admin.catalog", { action = "set", id = "axe", buybackCap = 9, prices = { survivor = { bidPrice = 60, buyback = true } } }).ok)
    tick()
    local saved = deep(world())
    for i = 1, 2 do
        local axe = instanceItem("Base.Axe")
        p.inventory:AddItem(axe)
        p.hours = 20 + i / 10
        local sale = cmd(p, "shop.sell", { id = "axe", itemIds = { axe:getID() }, revision = S.Shop.revision(), currency = "survivor" })
        assert(sale.ok, sale.error); tick()
    end
    H.setOnline({})
    p.hours = 21
    assert(start(saved) and L.getBalance("ann", "survivor").available == 0)
    return p
end
local function settle(p) H.setOnline({ p }); hello(p); proofPump("ann"); hello(p) end
do
    local p = sold()
    local calls = during(L, "post", 1)
    settle(p)
    local n = calls()
    local paid = L.getBalance("ann", "survivor").available
    check(S.off == "switch" and n == 2 and paid == 120, "HU: sales being paid again when the pause marker goes up are all paid")
    for _ = 1, 2 do assert(start()); settle(p) end
    check(L.getBalance("ann", "survivor").available == 120 and M.unclaimed("ann") == 0 and rows('"kind":"shop_sell"') >= 2
        and L.conservation("survivor") == 0, "HU: the next starts neither pay them again nor send the things back")
end
do
    local p = sold()
    marker = true
    settle(p)
    local none = L.getBalance("ann", "survivor").available
    assert(start()); settle(p)
    check(none == 0 and L.getBalance("ann", "survivor").available == 120 and M.unclaimed("ann") == 0,
        "HU: with the pause marker there first, the next start pays them, and still in money")
end

do
    fresh()
    local Wd, p = S.Wanted, seat("ann", 20)
    pay("ann", 1000)
    online(p)
    for i = 1, 3 do
        local created = cmd(p, "wanted.create", { item = "Base.Nails", qty = 1, options = { { kind = "coin", currency = "survivor", unitPrice = 10 * i } } })
        assert(created.ok, created.error)
    end
    local money = L.getBalance("ann", "survivor")
    local before, reserved = money.available, money.reserved
    H.setOnline({})
    for _, o in pairs(world().wanted.orders) do o.expiresAt = H.now() + 1000 end
    local calls = during(L, "post", 1)
    tick(Wd.SWEEP_EVERY_MS + 1); tick()
    local n, left, held = calls(), 0, 0
    for _, o in pairs(world().wanted.orders) do left = left + 1; if o.blocked then held = held + 1 end end
    check(S.off == "switch" and n == 1 and left == 2 and held == 0 and reserved == 60,
        "HU: the buy order being refunded when the pause marker goes up is closed, the next ones are untouched")
    for _ = 1, 2 do assert(start()); tick(Wd.SWEEP_EVERY_MS + 1); tick() end
    money = L.getBalance("ann", "survivor")
    check(count(world().wanted.orders) == 0 and money.available == before + 60 and money.reserved == 0
        and rows('"type":"wanted.closed"') == 3 and rows('"type":"wanted.held"') == 0 and L.conservation("survivor") == 0,
        "HU: the next start refunds the others, each once")
end

do
    fresh()
    local two = { hours = 0, sum = 0 }
    for i, m in ipairs(S.Rewards.milestones()) do if i <= 2 then two.hours, two.sum = m.days * 24 + 1, two.sum + m.amount end end
    local ann, bea = seat("ann"), seat("bea")
    H.setOnline({ ann, bea }); tick(S.Rewards.TICK_MS + 1)
    ann.hours, bea.hours = two.hours, two.hours
    local calls = during(L, "credit", 1)
    tick(S.Rewards.TICK_MS + 1)
    local n = calls()
    check(S.off == "switch" and n == 2 and L.getBalance("ann", "survivor").available == two.sum and L.getBalance("bea", "survivor").available == 0,
        "HU: the player being paid survival rewards when the pause marker goes up gets all that are due, the next player none yet")
    for _ = 1, 2 do assert(start()); H.setOnline({ ann, bea }); tick(S.Rewards.TICK_MS + 1); tick() end
    check(L.getBalance("ann", "survivor").available == two.sum and L.getBalance("bea", "survivor").available == two.sum and L.conservation("survivor") == 0,
        "HU: the next start pays the other player, and nobody twice")
end
do      -- what one tick of the mailbox, and of the listing files other tools read, does after another
    fresh()
    local p, id = claimed("ann")
    H.setOnline({ p }); hello(p); tick()
    M.entryOf("ann", id).claimedAt = H.now() - M.CLAIMED_TTL_MS
    local meta, reconcile, looked = world().meta, M.reconcile, 0
    M.reconcile = function(...) looked = looked + 1; return reconcile(...) end
    local calls = during(Rc, "observeSessions", 1)
    H.setNow(H.now() + M.PRUNE_EVERY_MS + 1)
    disk[S.DURABLE_FILE] = EC.jsonEncode({ realmId = meta.realmId, epoch = meta.epoch, seq = meta.seq, ts = H.now() })
    Rc.playerData(p).pendingOuts.x = {}          -- worth another look once a save is confirmed
    S.pollDurable(true)
    Rc.playerData(p).pendingOuts.x = nil
    tick()
    calls(); M.reconcile = reconcile
    check(S.off == "switch" and M.entryOf("ann", id) ~= nil and looked == 0,
        "HU: a player's records are not looked at again, nor the mailbox tidied, once the pause marker is up")
    assert(start()); H.setOnline({}); tick(M.PRUNE_EVERY_MS + 1); tick()
    check(M.entryOf("ann", id) == nil, "HU: the next start tidies the mailbox")
end
do
    fresh()
    local p, id = claimed("ann")
    p.dead = true; H.setOnline({})
    local calls = during(Rc, "observeSessions", 1)
    tick(M.PRUNE_EVERY_MS + 1)
    calls(); tick()
    check(S.off == "switch" and M.entryOf("ann", id).state == "settled" and Rc.life("ann") == 1 and rows('"k":"life"') == 1,
        "HU: who had left before the pause marker went up is still seen to in that tick, and it is on the disk")
end
do
    fresh(); tick(31000)
    local path = EC.ListingExchange.DIR .. "/live.json"
    local before, calls = disk[path], during(EC.ListingRequests, "flushSeen", 1)
    tick(31000)
    local n, kept = calls(), disk[path] == before
    assert(start()); tick(31000)
    check(before and n == 1 and kept and disk[path] ~= before, "HU: the listing files are not written once the pause marker is up, but at the next start")
end

-- ===== rentals =====
local E = EC.Entitlements
local function product(waits)
    local src = assert(EC.v1.registerSource({ modId = "HaltMod", displayName = { EN = "Halt" }, currencies = { "survivor" },
        reasonCodes = { "entitlement_purchase", "entitlement_renewal", "entitlement_refund" } }))
    assert(src.registerProduct({ id = "slot", nameKey = "K", instant = not waits, defaults = { permanentEnabled = false, permanentCurrency = "survivor",
        permanentPrice = 1000, permanentLimit = 3, rentalEnabled = true, rentalCurrency = "survivor", rentalPrice = 10, rentalLimit = 3,
        rentalDays = 1, graceHours = 24, reminderHours = 0, autoRenewAllowed = true } }).ok)
    return src
end
local function rent(src, name)
    pay(name, 100)
    assert(src.purchase(name, src.quote(name, "slot", "rental", 1).quote.id).ok)
end
local function renew(src, name, on, nth)
    local e = src.getEntitlement(name, "slot")
    assert(src.setAutoRenew(name, "slot", on, e.entitlement.revision, e.plan.revision, e.entitlement.rentals[nth or 1].id).ok)
end
do
    fresh()
    local src = product()
    rent(src, "ann"); tick(); renew(src, "ann", true); renew(src, "ann", false); tick()
    local journal = disk[E.JOURNAL_FILE] or ""
    local status, seen = S.durableStatus, 0
    S.durableStatus = function() return { seq = 1e9 } end
    src.onEntitlementChanged(function() seen = seen + 1; if seen == 1 then marker = true end end)
    tick(E.STEP_MS + 1); tick()
    local kept = seen > 0 and disk[E.JOURNAL_FILE] == journal and S.off == "switch"
    marker = false
    assert(start()); product()
    tick(E.STEP_MS + 1); tick(E.STEP_MS + 1)
    S.durableStatus = status
    check(#journal > 0 and kept and disk[E.JOURNAL_FILE] == "", "HU: the journal of ended rental consents is not cleared once the pause marker is up, but at the next start")
end
do
    fresh()
    local src, names = product(), { "ann", "bea", "cid" }
    for _, name in ipairs(names) do rent(src, name); renew(src, name, true) end
    tick(E.STEP_MS + 1)
    local function left() local n = {}; for i, name in ipairs(names) do n[i] = L.getBalance(name, "survivor").available end return table.concat(n, " ") end
    local before, calls = left(), during(L, "post", 1)
    tick(25 * 3600000); tick()
    local n, one = calls(), left()
    local events = rows('"type":"entitlement.order"')
    for _ = 1, 2 do assert(start()); product(); for _ = 1, 3 do tick(E.STEP_MS + 1) end end
    check(before == "90 90 90" and n == 1 and one ~= before and events == 4 and S.off == nil,
        "HU: the rental being renewed when the pause marker goes up is renewed whole, the next one not begun")
    check(left() == "80 80 80" and rows('"type":"entitlement.order"') == 6 and L.conservation("survivor") == 0,
        "HU: the next start renews the others, each once")
end
do
    fresh()
    local src = product()
    for i = 1, 2 do rent(src, "ann"); renew(src, "ann", true, i) end
    tick(E.STEP_MS + 1)
    local calls = during(L, "post", 1)
    tick(25 * 3600000); tick()
    local n, one = calls(), L.getBalance("ann", "survivor").available
    for _ = 1, 2 do assert(start()); product(); for _ = 1, 3 do tick(E.STEP_MS + 1) end end
    check(S.off == nil and n == 1 and one == 170 and L.getBalance("ann", "survivor").available == 160 and rows('"type":"entitlement.order"') == 4,
        "HU: of two rentals of the same thing the one being renewed when the pause marker goes up is renewed, the other at the next start")
end
do      -- two consents that end, and two whose end the journal could not take
    local commit, account = EC.Storage.commit, EC.Identity.account
    local function on()
        local n = 0
        for _, r in ipairs(world().entitlements.rows.HaltMod.ann.slot.rentals) do if r.auto and r.auto.on then n = n + 1 end end
        return n
    end
    local function written() return select(2, string.gsub(disk[E.JOURNAL_FILE] or "", '"k":"off"', "")) end
    local function journal(answer) EC.Storage.commit = function(path, ...) if path == E.JOURNAL_FILE then return answer(path, ...) end return commit(path, ...) end end
    local function pausing(...) marker = true; return commit(...) end
    fresh()
    local src = product()
    for i = 1, 2 do rent(src, "ann"); renew(src, "ann", true, i) end
    tick(E.STEP_MS + 1)
    journal(pausing)
    EC.Identity.account = function() return nil end
    tick(49 * 3600000); tick()
    local one, off = on(), S.off
    EC.Storage.commit, EC.Identity.account = commit, account
    check(off == "switch" and one == 1 and written() == 1, "HU: of two consents that end only the one under way when the pause marker goes up does")

    fresh(); src = product()
    for i = 1, 2 do rent(src, "ann"); renew(src, "ann", true, i) end
    tick(E.STEP_MS + 1)
    journal(function() return false end)
    for i = 1, 2 do pcall(renew, src, "ann", false, i) end
    local owed = on() == 0 and written() == 0
    journal(pausing)
    tick(E.JOURNAL_RETRY_MS + 1); tick(E.STEP_MS + 1); tick()
    one, off = written(), S.off
    EC.Storage.commit = commit
    for _ = 1, 2 do assert(start()); product(); tick(E.STEP_MS + 1); tick(E.STEP_MS + 1) end
    check(owed and off == "switch" and one == 1 and on() == 0, "HU: nor is the journal given a second one it could not take before")
end
-- payments that waited for the world save, proven at last
for _, names in ipairs({ { "ann", "bea", "cid" }, { "ann", "ann", "ann" } }) do
    fresh()
    local src = product(true)
    for _, name in ipairs(names) do rent(src, name) end
    local function begun()
        local n, waiting = 0, 0
        for _, row in pairs(world().entitlements.rows.HaltMod) do
            for _, r in ipairs(row.slot.rentals) do if r.pend then waiting = waiting + 1 elseif r.lease then n = n + 1 end end
        end
        return n .. " " .. waiting
    end
    local before, status, commit, told = begun(), S.durableStatus, EC.Storage.commit, 0
    S.durableStatus = function() return { seq = 1e9 } end
    src.onEntitlementChanged(function() told = told + 1 end)
    EC.Storage.commit = function(path, ...) if path == E.JOURNAL_FILE then marker = true end return commit(path, ...) end
    tick(E.STEP_MS + 1); tick()
    EC.Storage.commit = commit
    local first, off, once = begun(), S.off, told
    for _ = 1, 2 do assert(start()); product(true); tick(E.STEP_MS + 1); tick(E.STEP_MS + 1) end
    S.durableStatus = status
    check(before == "0 3" and off == "switch" and first == "1 2" and once == 1 and begun() == "3 0" and rows('"type":"entitlement.activated"') == 3
        and L.conservation("survivor") == 0,
        "HU: of three paid rentals the world save has just proven one begins when the pause marker goes up, the others at the next start, each once (" .. table.concat(names, " ") .. ")")
end

-- ===== what other mods, listings, files and record checks still wait for =====
do
    fresh()
    local src = product()
    local function credit(id) return src.credit("ann", "survivor", 5, { requestId = id, reasonCode = "entitlement_purchase" }) end
    world().config.sources.HaltMod.dailyMintCap = 1000
    assert(credit("a").ok)
    broken = true
    local refused, quote = credit("b"), src.quote("ann", "slot", "rental", 1)
    broken = false
    check(refused.error == "not_ready" and quote.error == "not_ready" and L.getBalance("ann", "survivor").available == 5 and credit("b").ok,
        "HU: a payment another mod asks for while the disk does not answer is refused, not made without a record")
    marker = true
    local tx = credit("c").txId
    tick()
    check(S.off == "switch" and rows('"txId":"' .. tx .. '"') == 2 and credit("d").error == "not_ready",
        "HU: one asked for as the pause marker goes up is made and recorded, the next one refused")
end
do
    fresh()
    local Mk, p = S.Market, seat("ann", 20)
    pay("ann", 1000); online(p)
    for _ = 1, 3 do
        local nails = instanceItem("Base.Nails")
        p.inventory:AddItem(nails)
        local listed = cmd(p, "market.list", { itemId = nails:getID(), price = 50, currency = "survivor" })
        assert(listed.ok, listed.error)
    end
    H.setOnline({})
    for _, l in pairs(world().market.listings) do l.expiresAt = H.now() + 1000 end
    local calls = during(Mk, "notify", 1)
    tick(Mk.SWEEP_EVERY_MS + 1); tick()
    local n, left = calls(), count(world().market.listings)
    for _ = 1, 2 do assert(start()); tick(Mk.SWEEP_EVERY_MS + 1) end
    check(n == 1 and left == 2 and count(world().market.listings) == 0 and M.unclaimed("ann") == 3,
        "HU: the expired listing being sent back when the pause marker goes up is sent, the others at the next start")
end
do
    fresh()
    local text, taken = "a", { 0, 0 }
    for i = 1, 2 do
        S.watchFile("halt-" .. i, function() return text end, function() return nil end, function() taken[i] = taken[i] + 1; marker = true end)
    end
    tick(S.WATCH_MS + 1); tick(S.WATCH_SETTLE_MS + 1); tick()
    text = nil
    check(S.off == "switch" and taken[1] == 1 and taken[2] == 0, "HU: a file edited by hand is not taken in once the pause marker is up")
end
do      -- two players whose records have been read at the same moment
    fresh()
    local J, ready = S.RecoveryJournal, nil
    local onReady, ticket, reconcile, seen = J.onReady, Rc.hasProofTicket, M.reconcile, {}
    J.onReady = function(fn) ready = fn; return onReady(fn) end
    assert(start())
    J.onReady = onReady
    H.setOnline({ seat("ann"), seat("bea") }); tick()
    Rc.hasProofTicket = function() return true end
    ready("ann"); ready("bea")
    Rc.hasProofTicket = ticket
    M.reconcile = function(p, ...) seen[#seen + 1] = p:getUsername(); marker = true; return reconcile(p, ...) end
    tick(); tick()
    M.reconcile = reconcile
    check(S.off == "switch" and #seen == 1, "HU: of two players to be judged again one is judged when the pause marker goes up, the next not begun")
end

-- ===== listing decisions and settings =====
local Lq, Lx, F = EC.ListingRequests, EC.ListingExchange, EC.Storage
do
    fresh()
    local Codec = EC.Codec
    assert(Lq.configure("external", true, Lq.info().configRev, "boss"))
    local types = { "LqMod.Gizmo1", "LqMod.Gizmo2", "LqMod.Gizmo3" }
    local ids = { "one", "two", "three" }
    for i, fullType in ipairs(types) do
        assert(Lq.create("ann", fullType, "Communications"))
        local c = Lq.latest(fullType)
        disk[Lx.DIR .. "/decisions/" .. ids[i] .. ".json"] = EC.jsonEncode({ schema = 1, realm = Lq.realm, epoch = Lq.epoch, batchId = ids[i],
            ruleRev = Codec.ruleRev(), expiresAt = H.now() + 120000, action = "deny", reason = "policy", cases = { { id = c.id, fullType = fullType, rev = c.rev } } }) .. "\n"
    end
    tick(2100)
    local calls = during(Lq, "host", 1)
    tick(2100); tick(2100)
    local n, done, waiting = calls(), 0, 0
    for i, fullType in ipairs(types) do
        local receipt = disk[Lx.DIR .. "/receipts/" .. ids[i] .. ".json"]
        if receipt and string.find(receipt, '"applied"', 1, true) and Lq.latest(fullType).status == "denied" then done = done + 1
        elseif not receipt and Lq.latest(fullType).status == "pending" then waiting = waiting + 1 end
    end
    check(S.off == "switch" and n == 1 and done == 1 and waiting == 2,
        "HU: the outside listing decision being carried out when the pause marker goes up is answered, the next ones not begun")
    assert(start()); for _ = 1, 3 do tick(2100) end
    local expired = 0
    for i in ipairs(types) do
        if string.find(disk[Lx.DIR .. "/receipts/" .. ids[i] .. ".json"] or "", '"expired"', 1, true) then expired = expired + 1 end
    end
    check(expired == 2 and Lq.info().error == nil, "HU: the next start answers those as expired: a decision never outlives the run it was made for")
    local function answers() local n = 0; for _, id in ipairs(ids) do if disk[Lx.DIR .. "/receipts/" .. id .. ".json"] then n = n + 1 end end return n end
    for _, id in ipairs(ids) do disk[Lx.DIR .. "/receipts/" .. id .. ".json"] = nil end
    assert(start())
    calls = during(F, "commit", 1)
    tick(2100)
    calls()
    local first = answers()
    assert(start()); tick(2100)
    check(S.off == nil and first == 1 and answers() == 3, "HU: lost answers are written again one by one, the rest at the next start")
end

-- ===== the desk changes a listing switch while the disk fails at any point of it =====
do
    local SET, open, look = Lx.DIR .. "/settings.json", getFileWriter, getFileReader
    -- The k-th listing file opened for writing from here on goes wrong:
    -- once, dead: it is not opened, nor any after it. cut: it is emptied, and what is written to it is lost.
    -- blink, blind: it is written, but the next look at it fails, or every one.
    local function jam(k, mode)
        local n, hidden = 0, nil
        getFileWriter = function(path, create, append)
            if not string.find(path, "/listing", 1, true) then return open(path, create, append) end
            n = n + 1
            if n < k or n > k and mode ~= "dead" then return open(path, create, append) end
            if mode == "once" or mode == "dead" then return nil end
            if mode ~= "cut" then hidden = path; return open(path, create, append) end
            open(path, create, append)
            return { write = function() end, writeln = function() end, close = function() end }
        end
        getFileReader = function(path, create)
            if path ~= hidden then return look(path, create) end
            if mode == "blink" then hidden = nil end
        end
        return function() getFileWriter, getFileReader = open, look; return n end
    end
    local function change(field, value) return Lq.configure(field, value, Lq.info().configRev, "boss") end
    local function pendingOf(path) return (disk[path .. ".pending.json"] or "") ~= "" end
    local WAS = { enabled = true, requireApproval = true, external = false }
    -- what the desk shows and what a player may do
    local function runs(want)
        local info = Lq.info()
        for name in pairs(WAS) do if info[name] ~= want[name] then return false end end
        return info.error == nil and Lq.direct() == not want.requireApproval
    end
    -- `value` for this switch, the old value for the others
    local function inForce(field, value)
        local want = deep(WAS)
        want[field] = value
        return runs(want)
    end
    -- the last switches that reached the history; opened to other tools only with the grant that `root` has saved
    local function landed(root)
        local want = WAS
        for line in string.gmatch(disk[Lq.FILE], "[^\n]+") do
            local e = EC.jsonDecode(line)
            if e and e.op == "config" then
                want = { enabled = e.enabled, requireApproval = e.requireApproval, external = e.external and e.grant == root.listingGrant }
            end
        end
        return want
    end
    local function filed()
        local info, file = Lq.info(), EC.jsonDecode(disk[SET] or "")
        for name in pairs(WAS) do if not file or file[name] ~= info[name] then return false end end
        return info.settingsError == false
    end
    local function ask(name) return Lq.create(name, "LqMod.Gizmo1", "Communications") end

    fresh(); ask("ann")
    local lift = jam(1000)
    assert(change("requireApproval", false))
    local opens, wrong, tried, refused, stopped = lift(), {}, 0, 0, 0
    for _, case in ipairs({ { "enabled", true }, { "enabled", false }, { "requireApproval", true }, { "requireApproval", false },
        { "external", false }, { "external", true }, { "external", true, "not in a save yet" } }) do
        local field, was = case[1], case[2]
        local granted = was and not case[3]
        for _, mode in ipairs({ "once", "dead", "cut", "blink", "blind" }) do
            for k = 1, opens do
                for _, after in ipairs({ "poll", "restart", "crash", "requests, restart", "again, restart", "other, crash", "restart, listing files still refused" }) do
                    fresh(); ask("ann")
                    local saved, label = deep(world()), field .. " " .. tostring(was) .. ", " .. mode .. " " .. k .. ", " .. after
                    if was ~= WAS[field] then assert(change(field, was)) end
                    if not case[3] then saved = deep(world()) end
                    local function bad(why) wrong[#wrong + 1] = label .. ": " .. why end
                    lift = jam(k, mode)
                    local ok, why = change(field, not was)
                    local locked, value = Lq.locked(), was
                    tried = tried + 1
                    if ok then value = not was
                    elseif locked then
                        stopped = stopped + 1
                        if why ~= "read_failed" or Lq.direct() then bad("stopped, answered " .. tostring(why)) end
                    else
                        refused = refused + 1
                        if why ~= "file_write_failed" then bad("refused, answered " .. tostring(why)) end
                    end
                    if not locked and not inForce(field, value) then bad("not what the desk was told") end
                    -- (three files are opened for the settings, three for the history, three for the settings again)
                    if mode == "blink" and k == 6 and not ok then bad("the history has it, and it was not looked at twice") end
                    if string.find(disk[SET] or "", '"' .. field .. '":' .. tostring(not was), 1, true) and not ok then bad("refused, but in the file") end
                    if string.find(after, "still refused", 1, true) then
                        lift(); lift = jam(1, "dead")
                        assert(start())
                        if not locked and not inForce(field, value) then bad("in force at a start that cannot write") end
                        for _ = 1, 2 do tick(S.WATCH_MS + 1) end
                    end
                    lift()
                    local other = after == "other, crash" and not locked and not pendingOf(SET)
                    if string.find(after, "requests", 1, true) and not locked and Lq.info().enabled and Lq.info().requireApproval then
                        for i = 1, 3 do if not Lq.participate("voter" .. i, Lq.latest("LqMod.Gizmo1").id, "support") then bad("takes no votes") end end
                    elseif after == "again, restart" and not locked and not pendingOf(SET) then
                        if not change(field, not was) then bad("cannot be asked for again") end
                        value = not was
                    elseif other then       -- another switch, refused as well: nothing of the first one comes back with it
                        lift = jam(4, "dead")
                        if Lq.configure(field == "enabled" and "requireApproval" or "enabled", false, Lq.info().configRev, "boss") then bad("the other one accepted") end
                        lift()
                    end
                    local crash = string.find(after, "crash", 1, true)
                    local want = landed(crash and saved or world())
                    if crash then assert(start(saved)) elseif string.find(after, "restart", 1, true) then assert(start()) end
                    for _ = 1, 3 do tick(S.WATCH_MS + 1) end
                    if pendingOf(Lq.FILE) then
                        if not locked or not Lq.locked() or Lq.direct() then bad("not stopped") end
                    elseif not locked then
                        if crash and field == "external" and not granted then value = false end      -- a grant in no save is none
                        if not inForce(field, value) then bad("not kept") end
                        if not filed() and not (pendingOf(SET) and Lq.info().settingsError) then bad("the file does not follow") end
                    elseif after ~= "poll" and (Lq.locked() or not filed()) then bad("the file does not follow after the stop")
                    elseif after ~= "poll" and not runs(want) then bad("not what the history holds after the stop")
                    elseif Lq.info().external then bad("open after the stop") end
                end
            end
        end
    end
    check(#wrong == 0 and refused > 0 and stopped > 0, "HU: a listing switch the desk changes while the disk fails is what the desk was told, now, at the next start and in the file: "
        .. tried .. " tried, " .. refused .. " refused, " .. stopped .. " stopped" .. (wrong[1] and " (" .. #wrong .. " wrong, " .. wrong[1] .. ")" or ""))

    fresh(); ask("ann")
    local write = F.write
    F.write = function(path, ...)
        local ok = write(path, ...)
        if path == Lq.FILE then marker = true; disk = { [ROOT .. "epochs.json"] = '{"epoch":"1700000000000","n":1}\n' } end
        return ok
    end
    local ok, why = change("requireApproval", false)
    F.write = write
    check(not ok and why == "read_failed" and Lq.locked() and not Lq.direct() and count(disk) == 1,
        "HU: with another folder put there in the middle of it the desk is not told that it is saved")
end

-- ===== what is still owed after the stop =====
do
    fresh()
    local option = { value = 0 }
    function option.getValue() return option.value end
    function option.setValue(_, v) option.value = v end
    local options = getServerOptions
    getServerOptions = function() return { getOptionByName = function(_, name) return name == "SaveWorldEveryMinutes" and option or nil end } end
    local function asked()
        assert(start()); tick(3600000); S.needWorldSave(world().meta.seq + 1); tick(3600000)
        return option.value
    end
    local set = asked()
    marker = true; tick(); tick()
    local after = option.value
    option.value = set; tick(); tick()          -- from here on it is somebody else's
    local later = option.value
    option.value = 0
    local again = asked()
    option.value = 45           -- its owner chose something else meanwhile
    marker = true; tick(); tick()
    local kept = option.value
    getServerOptions = options
    check(set > 0 and after == 0 and later == set and again > 0 and kept == 45,
        "HU: the world save interval Economy had set for itself goes back once, unless someone changed it since")

    fresh()
    local hal, item, told = H.fakePlayer("hal"), instanceItem("Base.Axe"), 0
    item.getContainer = function() return {} end           -- in a bag: the notice waits until the player stands somewhere
    hal.current = nil
    local sync = syncItemModData
    syncItemModData = function() told = told + 1 end
    S.syncItem(hal, item)
    marker = true; tick()
    local before = told
    hal.current = {}
    for _ = 1, 5 do tick() end
    syncItemModData = sync
    check(S.off == "switch" and before == 0 and told == 1, "HU: a player who could not be told of an item change yet is still told after the stop, once")
end

-- ===== back to the plain harness =====
fresh()
for _, name in ipairs(REPLACED) do _G[name] = kept[name] end
EC.log = plainLog
S.Terminal.near, SV.ShopBuybackEnabled, SV.ShopBuybackPerAccountDaily, SV.ShopBuybackServerDaily = near, buyback[1], buyback[2], buyback[3]
H.setOnline({})
H.store()[EC.MODDATA_KEY] = {}
H.fire("OnServerStarted")
