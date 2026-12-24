-- Last harness scenario: two physical trees, with fallback on reads but not writes.
local check, files, clientFile = ...
local EC = MinidoracatEconomy
local S, F = EC.Server, EC.Storage
local base = getMyDocumentFolder()
local legacy = base .. "/Lua/MinidoracatEconomy"
local current = base .. "/mod_storage/minidoracateconomyfor42/MinidoracatEconomy"
local old = { [S.EPOCHS_FILE] = { lines = { '{"epoch":"1","loadedSeq":1}', '{"epoch":"2","loadedSeq":2}' }, opens = 0 } }
local reader, writer = getFileReader, getFileWriter
local blocked = false
function getModStorage()
    return { list = function() return { size = function() return 0 end } end }
end
function fileExists(path)
    if path == base .. "/MinidoracatEconomy.switch" then return blocked end
    if path == legacy then return old ~= nil end
    if string.sub(path, 1, #legacy + 1) == legacy .. "/" then return old ~= nil and old["MinidoracatEconomy" .. string.sub(path, #legacy + 1)] ~= nil end
    return path == current or string.sub(path, 1, #current) == current and files["MinidoracatEconomy" .. string.sub(path, #current + 1)] ~= nil
end
function getFileReader(path, create)
    if old and old[path] and not files[path] then
        local i = 0
        return { readLine = function() i = i + 1; return old[path].lines[i] end, close = function() end }
    end
    return reader(path, create)
end
files[S.EPOCHS_FILE] = { lines = { '{"epoch":"3","loadedSeq":9}' }, opens = 0 }
check(not S.initModData() and S.off == "both" and files[S.EPOCHS_FILE].opens == 0 and #old[S.EPOCHS_FILE].lines == 2,
    "two plausible histories: never choose or overwrite either one")
files[S.EPOCHS_FILE], old = old[S.EPOCHS_FILE], nil
blocked = true
check(not S.initModData() and files[S.EPOCHS_FILE].opens == 0, "even a complete tree stays closed during cutover")
blocked = false
local epochs = files[S.EPOCHS_FILE]
getFileReader = function(path, create)
    if path ~= S.EPOCHS_FILE then return reader(path, create) end
    local first = true
    return { readLine = function() if first then first = false; return epochs.lines[1] end end, close = function() end }
end
check(not S.initModData() and epochs.opens == 0 and #epochs.lines == 2,
    "a Java read returning zero values after one row is not EOF and cannot start a new epoch")
getFileReader = reader
local a, b = epochs.lines[1], epochs.lines[2]
local c = S.initModData()
epochs = files[S.EPOCHS_FILE]
local third = epochs.lines[3]
check(c and #epochs.lines == 3 and epochs.lines[1] == a and epochs.lines[2] == b and EC.jsonDecode(third).epoch == c.meta.epoch,
    "after the offline move the first new epoch follows A and B")
local restarted = S.initModData() and S.initModData()
epochs = files[S.EPOCHS_FILE]
check(restarted and #epochs.lines == 5 and epochs.lines[3] == third and S.startIndex == 3,
    "two more starts keep the same third row and advance the start count")
for _, rows in ipairs({ {}, { a, "{" } }) do
    files[S.EPOCHS_FILE] = { lines = rows, opens = 0 }
    check(not S.initModData() and files[S.EPOCHS_FILE].opens == 0, "empty or malformed epoch history is not a new world")
end
files[S.EPOCHS_FILE] = epochs
for i = 6, S.EPOCHS_KEEP do epochs.lines[i] = EC.jsonEncode({ epoch = tostring(i), loadedSeq = i }) end
getFileWriter = function(path, create, append)
    local w = writer(path, create, append)
    if path == S.EPOCHS_FILE then
        local put = w.writeln
        w.writeln = function(self, line) put(self, line); self.writeln = function() end end
    end
    return w
end
local stopped = not S.initModData()
getFileWriter = writer
local previous = files[S.EPOCHS_FILE .. ".pending.json"].lines
check(stopped and #previous == S.EPOCHS_KEEP + 1 and previous[2] == a and previous[4] == third
    and not S.initModData() and #files[S.EPOCHS_FILE].lines == 1,
    "a valid short prefix left by interrupted compaction cannot replace the prior complete history")
local p = EC.Identity.FILE
local exists = cacheFileExists
cacheFileExists = function() error("I/O") end
check(F.exists(p) == nil and not F.read(p, 1), "an existence check failure is not an empty file")
cacheFileExists = exists
files[p] = { lines = { "a", "b" }, opens = 0 }
getFileWriter = function(path, create, append)
    if path == p then files[p].lines = {}; return nil end
    return writer(path, create, append)
end
check(not F.commit(p, { "new" }, 10) and not F.clear(p) and files[p .. ".pending.json"].lines[3] == "b",
    "failed open after truncation retains the complete pre-write history")
files[p].lines = { "a", "b" }
files[p .. ".pending.json"] = nil
-- the end of this file cannot be read, so it is written anew instead of added to
local originalInput = getFileInput
getFileInput = function(path) if path ~= p then return originalInput(path) end end
getFileWriter = function(path, create, append)
    local w = writer(path, create, append)
    if path == p then
        local put = w.writeln
        w.writeln = function(self, line) if line == "c" then put(self, line) end end
    end
    return w
end
check(not F.commit(p, { "c" }, 10, true, 2) and files[p .. ".pending.json"].lines[3] == "b",
    "the expected last row alone cannot confirm a missing prefix")

-- A real reader returns an unterminated last row just like any other row.
local bytes, cut, rejectRead = "A\nB", true, false
getFileReader = function(path, create)
    if path ~= p then return reader(path, create) end
    if rejectRead then return nil end
    local at = 1
    return { readLine = function()
        if at > #bytes then return nil end
        local stop = string.find(bytes, "\n", at, true) or #bytes + 1
        local row = string.sub(bytes, at, stop - 1)
        at = stop + 1
        return row
    end, close = function() end }
end
getFileWriter = function(path, create, append)
    if path ~= p then return writer(path, create, append) end
    if not append then bytes = "" end
    return { writeln = function(_, row)
        bytes = bytes .. row .. (cut and row == "C" and "" or "\n")
    end, close = function() if not cut then rejectRead = true end end }
end
files[p .. ".pending.json"] = nil
check(F.commit(p, { "C" }, 10, true, 2) and bytes == "A\nB\nC", "unterminated B stays separate from C")
cut = false
check(not F.commit(p, { "D" }, 10, true, 3) and bytes == "A\nB\nC\nD\n" and not F.clear(p)
    and files[p .. ".pending.json"].lines[4] == "C", "lost final LF and failed read-back preserve A/B/C for review")
bytes, rejectRead = "A\nB\n", false
files[p .. ".pending.json"] = nil
getFileInput = function()
    local pos = 0
    return { available = function() return #bytes end, skipBytes = function(_, n) pos = n; return n end,
        read = function() return string.byte(bytes, pos + 1) end, close = function() end }
end
local inPlace = false
getFileWriter = function(path, create, append)
    if path ~= p then return writer(path, create, append) end
    inPlace = append
    return { writeln = function(_, row) bytes = bytes .. string.sub(row, 1, 1) end, close = function() end }
end
check(not F.commit(p, { "CC" }, 10, true, 2) and inPlace and bytes == "A\nB\nC"
    and files[p .. ".pending.json"].lines[1] == "previous-bytes=4", "a torn append keeps the prefix in place and records its byte boundary")
getFileInput = originalInput
getFileReader, getFileWriter = reader, writer
EC.Identity.load()
EC.Identity.load()
check(EC.Identity.status().unreadable, "two identity reloads cannot accept an unconfirmed write")
local pending = p .. ".pending.json"
files[pending] = nil
getFileWriter = function(path, create, append)
    if path == pending and files[pending] then return nil end
    return writer(path, create, append)
end
local unconfirmed = not F.commit(p, { "verified" }, 10)
getFileWriter = writer
check(unconfirmed and files[p].lines[1] == "verified" and not F.clear(p) and not F.commit(p, { "again" }, 10),
    "a failed pending clear blocks another write even when the new main file is complete")
check(F.ready(), "the new tree alone, with no old tree or switch marker, opens")
old = { [S.EPOCHS_FILE] = { lines = {} } }
check(not F.ready(), "an old tree that reappears beside the new one closes it again")
old = nil
check(EC.safeName("con") == "acct.con" and EC.safeName("Lpt9") == "acct.Lpt9"
    and EC.safeName("acct.con") == "acct_x002e_con" and EC.safeName("COM10") == "COM10",
    "device names have a distinct path without remapping ordinary login names")
files[S.EPOCHS_FILE .. ".pending.json"] = nil
files[S.EPOCHS_FILE] = { lines = { a, b }, opens = 0 }
ModData.get(EC.MODDATA_KEY).meta.epoch = "2"
local running = assert(S.initModData())
EC.Export.enqueue("MinidoracatEconomy/audit/test.json", "{}")
local queue, seq = EC.Export.queuedLines(), running.meta.seq
blocked = true
S.nextWork()
blocked = false
local rejected = EC.v1.post({})
check(rejected.error == "not_ready" and EC.Ledger.post({}).error == "not_ready" and EC.Export.flush() == 0
    and EC.Export.queuedLines() == queue and running.meta.seq == seq and not S.storageActive(),
    "a mid-session switch stops integrations, money and pending output until a restart")

-- Never accept a marker and PNG from different roots, or a same-length stale image.
function getFileSeparator() return "/" end
function getServerIP() return "local" end
function getServerPort() return 1 end
function getPlayer() return {} end
local image = "new-image"
local hash = EC.hashHex(EC.hashUpdate(EC.hashInit(), image))
local name = "MinidoracatEconomy/cache/local_95_1_cat_" .. hash
local png, marker = name .. ".png", name .. ".ok"
local abs = EC.storageBase() .. "/"
local disk, fallback = {}, { [png] = "old-image", [marker] = hash }
local loads, asks = 0, 0
function fileExists(path) return disk[string.sub(path, #abs + 1)] ~= nil end
function getFileInput(rel)
    local bytes = disk[rel] or fallback[rel]
    if not bytes then return nil end
    local i = 0
    return { available = function() return #bytes end, read = function() i = i + 1; return string.byte(bytes, i) end, close = function() end }
end
function getFileOutput(rel)
    disk[rel] = ""
    return { write = function(_, byte) disk[rel] = disk[rel] .. string.char(byte) end, close = function() end }
end
function getTexture(path)
    loads = loads + 1
    if path == current .. "/cache/local_95_1_cat_" .. hash .. ".png" then return disk[png] end
end
function sendClientCommand(_, _, command) if command == "icon.get" then asks = asks + 1 end end
EC.Client = { handlers = {}, currencies = { { id = "cat", iconHash = hash, iconBytes = #image } } }
local function enter()
    local ic = assert(loadfile(clientFile))()
    ic.onTick()
    return ic
end
local ic = enter()
check(asks == 1 and loads == 0, "a legacy cache is a miss in the new client")
EC.Client.handlers["icon.data"]({ currency = "cat", hash = hash, bytes = #image, n = 1, i = 1, text = image })
ic.onTick()
check(ic.texture("cat") == image and disk[marker] == hash and fallback[png] == "old-image",
    "the client loads the downloaded image by its active absolute path without touching the old copy")
check(enter().texture("cat") == image and asks == 1, "a fresh session reuses the verified local pair")
disk[marker] = nil
check(not enter().texture("cat") and asks == 2, "a legacy marker does not authorize a new PNG")
disk[marker], disk[png] = hash, fallback[png]
check(not enter().texture("cat") and asks == 3, "a same-size wrong PNG is fetched again")

image = string.rep("x", EC.ICON_MAX_BYTES)
hash = EC.hashHex(EC.hashUpdate(EC.hashInit(), image))
name = "MinidoracatEconomy/cache/local_95_1_cat_" .. hash
png, marker = name .. ".png", name .. ".ok"
disk[png], disk[marker] = image, hash
EC.Client.currencies[1] = { id = "cat", iconHash = hash, iconBytes = #image }
local big = enter()
local first = big.texture("cat")
for i = 2, math.ceil(#image / big.WRITE_PER_TICK) do big.onTick() end
check(not first and big.texture("cat") == image and asks == 3, "large cache hits verify over multiple frames without a download")
getTexture = function() return nil end
local broken = enter()
for i = 1, math.ceil(#image / broken.WRITE_PER_TICK) + 2 do broken.onTick() end
check(not broken.texture("cat") and asks == 3, "a decoder failure cannot trigger repeated downloads of identical bytes")
