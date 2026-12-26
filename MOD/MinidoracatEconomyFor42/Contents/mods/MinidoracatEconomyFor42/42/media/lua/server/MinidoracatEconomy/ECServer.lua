-- MinidoracatEconomyFor42 — server authority (dedicated GameServer only; never -coop).
--
-- Engine references (snapshot 42.20.4-20260826):
--   OnServerStarted / OnClientCommand   LuaEventManager.java:729 ; ModData loaded before it
--                                       (stage A: loadedSeq read back correctly after restart)
--   sendServerCommand                   LuaManager.java:8942
--   ModData.getOrCreate                 ModData.java:16-49 ; persisted only in QueuedSaveAll
--                                       (ServerMap.java:409); transmit() from a client is not
--                                       validated (GlobalModData.java:112-150) -> this table is never
--                                       transmitted and the client must never transmit it either
--   ECIdentity distinguishes a character login from its historical wallet.

if not MinidoracatEconomy or not MinidoracatEconomy.makeId then
    require "MinidoracatEconomy/ECCore"
end
local EC = MinidoracatEconomy
if not EC or not EC.makeId then
    error("MinidoracatEconomy shared core failed to load")
end

EC.Server = EC.Server or {}
local S = EC.Server

-- media/lua/server files are also loaded by MP clients; only the dedicated server is authority.
S.AUTHORITY = isServer()

-- S.off: why Economy does not run (nil while it does), and what the server owner does about it. The
-- client words the same keys (IGUI_MinidoracatEconomy_Off_*).
local OFF_HELP = {
    switch = "MinidoracatEconomy.switch is in the server's Zomboid folder. Finish the file work, delete that marker, then restart",
    both = "Lua/MinidoracatEconomy and mod_storage/minidoracateconomyfor42 both hold Economy records, and the line above says why they were not joined. Stop the server and merge them (README, 42.23 storage section); delete neither",
    companion = "the deposit companion has used Lua/MinidoracatEconomy, or has left files in the new folder, so nothing is copied automatically. Stop the server and move it by hand (README, 42.23 storage section)",
    fresh = "this world has never run Economy, but the Economy files are the records of another one. Stop the server, move Lua/MinidoracatEconomy and mod_storage/minidoracateconomyfor42/MinidoracatEconomy to a backup (skip one that is not there), then restart",
    files = "the Economy folder does not match this world's save. Stop the server and restore both from backups taken at the same time",
    unfinished = "the copy to mod_storage was cut short and Lua/MinidoracatEconomy is gone. Put that folder back and restart; the copy starts over",
    migration = "the 42.22 files could not be copied; Lua/MinidoracatEconomy was not changed. Fix the file named above, or disk space and permissions, then restart",
    unknown = "Economy's files cannot be read or written. Check disk space and folder permissions, then restart",
}

local function turnOff(reason)
    S.off = OFF_HELP[reason] and reason or "unknown"
    EC.log("Economy is OFF (" .. S.off .. "): " .. OFF_HELP[S.off])
end

-- While Economy is off nobody else answers: say why, or every page waits for its timeout.
local toldAt = {}
function S.tellOff(player)
    if not S.off or not player then return end
    local id, now = player:getOnlineID(), EC.now()
    local last = toldAt[id]
    if last and now >= last and now - last < 2000 then return end
    toldAt[id] = now
    sendServerCommand(player, EC.COMMAND_MODULE, "identity.unverified", { off = S.off })
end

-- A claim leaves a mark in the character's save, beside the things it handed over (ECRecovery anchorClaim). In a character
-- that comes in it proves the claim as those things would: hours 0. No death is recorded while Economy is off, so
-- characters are looked at then as well.
-- The mark can only withhold: without one the usual rules decide, and nothing may ever be given because of one.
if S.AUTHORITY then
    function S.settleMarks(player, login)
        local p, root = player:getModData()[EC.PLAYER_MODDATA_KEY], ModData.get(EC.MODDATA_KEY)
        if type(p) ~= "table" or type(p.marks) ~= "table" or type(root) ~= "table" or type(root.mailbox) ~= "table" then return end
        -- the login's own box, and that of the account it shares (S.groupOf is not there while Economy is off)
        local merged = type(root.identity) == "table" and root.identity.merged
        local alias = type(merged) == "table" and merged[login]
        -- what this very character claimed since it came in may not have reached its save yet
        local session = S.Recovery and S.Recovery.knownSession(player)
        local kept = {}
        for _, name in ipairs({ login, type(alias) == "table" and alias.into or nil }) do
            local box = root.mailbox.byOwner[name]
            for _, entry in pairs(box and box.entries or {}) do
                if entry.state == "claimed" and entry.claimMark and p.marks[entry.claimMark] and (entry.claimLogin or entry.owner) == login then
                    kept[entry.claimMark] = true
                    if entry.lifeBreak == nil and not (session and entry.claimSess == session.sid) then entry.claimHours = 0 end
                end
            end
        end
        p.marks = kept
    end

    -- While Economy is off, once for each character there.
    local seen = {}
    Events.OnTickEvenPaused.Add(function()
        if not S.off then return end
        local here, players = {}, getOnlinePlayers()
        for i = 0, (players and players:size() or 0) - 1 do
            local player = players:get(i)
            if player and instanceof(player, "IsoPlayer") and not instanceof(player, "IsoAnimal") and player:getPlayerNum() == 0 then
                here[player] = true
                if not seen[player] then S.settleMarks(player, player:getUsername()) end
            end
        end
        seen = here
    end)
end

if S.AUTHORITY then
    require "MinidoracatEconomy/ECStorage"
    local ok, state = pcall(EC.Storage.state)
    if not ok or state ~= "ready" and state ~= "old" and state ~= "both" then
        S.AUTHORITY = false
        turnOff(ok and state or "unknown")
        Events.OnClientCommand.Add(function(module, command, player)
            if module == EC.COMMAND_MODULE then S.tellOff(player) end
        end)
    end
end
if not S.AUTHORITY then
    return S
end

local COMMAND_COOLDOWN_MS = 500        -- per player per command; the first call is always accepted

local md = nil                          -- Global ModData root (EC.MODDATA_KEY)
local lastCommandAt = {}                -- [username][command] = ms

-- Does Economy run? What has begun is finished, however long it takes: only S.nextWork changes the answer.
function S.storageActive()
    return S.AUTHORITY and not S.off
end

-- Asked between two pieces of work: each tick and command, and in a list before the next order, player or
-- lease. False from here on once the pause marker is there or the files cannot be trusted; a running server
-- must not resume a different tree when the marker disappears.
function S.nextWork()
    if not S.storageActive() then return false end
    local ok, state = pcall(EC.Storage.state)
    -- "old" or "both" before the world is up: other mods may register, S.initModData carries the files over next.
    if ok and (state == "ready" or (state == "old" or state == "both") and not md) then return true end
    S.AUTHORITY = false
    turnOff(ok and state or "unknown")
    -- an open panel hears it now, not at its next click
    local seats = S.seats()
    for i = 0, (seats and seats:size() or 0) - 1 do S.tellOff(seats:get(i)) end
    return false
end

-- The server tick below asks S.nextWork once before all module ticks, in registration order.
function S.addTick(fn)
    Events.OnTickEvenPaused.Add(function()
        if S.AUTHORITY and md then fn() end
    end)
end

-- Durable watermark of THIS uptime (see the durable watermark section below). Process memory
-- only, never ModData: a seq some earlier uptime confirmed says nothing about the save this
-- uptime actually loaded.
local durableSeq = nil                  -- highest seq of this epoch confirmed to be inside a save
local durableAt = nil                   -- local ms when that marker was accepted
local durableState = "idle"             -- outcome of the last poll (S.durableStatus().status)
local durablePolledAt = 0
local durableConfirmed = false         -- a marker was accepted at least once this uptime

-- World-file watch of THIS uptime (see the world save watch section below), process memory too.
-- polledAt/tickAt/gapMax: its throttle and the longest tick gap of the current poll window;
-- path: nil until the .bin was located once, then "ok" or why not; rel: that .bin under the
-- saves root; baseMin/baseSeq: file minute and md.meta.seq at the last valid reading; sound: the
-- last reading saw a .bin with a minute and no tmp; seq: what the world file confirmed, seqAt:
-- when it last moved, seqSaves: the believed saves seen since (that one included); trusted: the
-- highest of that confirmed while the source was believed, never lowered this uptime (the weak
-- watermark); lagSeq/lagAt/lagSaves: a point the world file confirmed that an accepted companion
-- marker has not reached yet, when the world file confirmed it, and the believed saves seen since
-- (that one included); once the companion reaches it they start over at `seq` with its time and
-- saves, which may skip points in between (a later stand-in, never an earlier one); lagOn: the
-- world file stands in for that companion until it reaches lagSeq;
-- saves/firstSaveAt/lastSaveAt: the saves seen; stallMax/stallAssist: the longest tick gap around
-- one, and whether the assist had asked for that one; paceAt/saveGapMax: the last save the assist
-- did not ask for and the longest time between two of those; skipRun: saves in a row this start's
-- own epochs.json line was missing for; disabled: why the watermark stops moving; startedAt: the
-- start; need: the newest seq the transfer side asked a world save for (S.needWorldSave), until a
-- save confirmation reaches it; assist/assistFrom/assistTo/assistCleared/engine: the save
-- assist and the engine value read last; assistLoose: the assist's value left the engine before
-- its save was seen, so the next save seen may still be that one;
-- assistSaves: the saves seen when it set the engine;
-- assistCount: the saves it asked for this uptime; engineSince: since when that value is positive;
-- overdueLogged: its saves not showing up was logged; setFailed/restoreFailed/changeFailed: an
-- engine write that was refused, logged once.
local function newWorldWatch()
    return { polledAt = 0, gapMax = 0, saves = 0, skipRun = 0, startedAt = EC.now(), assist = "idle" }
end
local world = newWorldWatch()

-- The engine writes every packet to a player into one fixed 1,000,000-byte buffer
-- (UdpConnection.java:40, 198-202). sendServerCommand (GameServer.java:3460-3482) catches only
-- IOException, so a larger table raises BufferOverflowException: the reply is lost and the
-- connection's send lock is never released (endPacket unlocks, :303-319). S.wireBytes is an upper
-- bound of what TableNetworkUtils writes: a type byte, then an 8-byte double, a 1-byte boolean, a
-- 4-byte count plus the entries, or a string as a 2-byte length plus UTF-8 (TableNetworkUtils.java:
-- 30-41, 78-93; GameWindow.java:1263-1272). Kahlua strings are UTF-16 units, at most 3 UTF-8 bytes
-- each; standard Lua (the harness) already counts bytes.
S.REPLY_MAX_BYTES = 900000
local charOK, char256 = pcall(string.char, 256)
local UTF16 = charOK and string.byte(char256) == 256
function S.wireBytes(v)
    local t = type(v)
    if t == "string" then
        if not UTF16 then return 3 + #v end
        local _, wide = string.gsub(v, "[^\1-\127]", "")
        return 3 + #v + 2 * wide
    end
    if t == "number" then return 9 end
    if t == "boolean" then return 2 end
    if t ~= "table" then return 0 end
    local n = 5
    for k, x in pairs(v) do n = n + S.wireBytes(k) + S.wireBytes(x) end
    return n
end

-- A reply that would not fit is never handed to the engine: a request is answered with
-- reply_too_large (the client's pending slot is freed and the page says why), a push is dropped.
-- Both are logged. The lists that can grow are bounded where they are built; this is the net.
local function reply(player, command, args)
    -- Pending jobs can outlive a login or a shared-wallet grant.
    if command ~= "identity.unverified" and not S.principal(player) then
        if command ~= "admin.identity" or not args or args.error ~= "write_failed" then return end
        args = { ok = false, error = "write_failed", requestId = args.requestId }
    end
    args = args or {}
    local size = S.wireBytes(args)
    if size > S.REPLY_MAX_BYTES then
        EC.log("reply " .. tostring(command) .. " not sent: about " .. size .. " bytes, over the packet limit")
        if args.requestId == nil then return end
        args = { ok = false, error = "reply_too_large", requestId = args.requestId }
    end
    sendServerCommand(player, EC.COMMAND_MODULE, command, args)
end
S.reply = reply

-- ---------- identity ----------

-- S.login identifies the character save. S.principal authorizes current wallet use.
S.login = S.login or function() return nil end
S.principal = S.principal or function() return nil end

-- This is historical attribution, not permission to act for the account.
function S.accountOf(name)
    return (S.Identity and S.Identity.route(name)) or name
end

function S.sameAccount(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    return a == b or S.accountOf(a) == S.accountOf(b)
end

-- Claims are reconciled against the original login even after its access is disabled.
function S.groupOf(name)
    local account = S.accountOf(name)
    local out = { account }
    local merged = md and type(md.identity) == "table" and md.identity.merged
    if type(account) ~= "string" or type(merged) ~= "table" then return out end
    for alias in pairs(merged) do
        if alias ~= account and S.Identity.route(alias) == account then out[#out + 1] = alias end
    end
    return out
end

-- The raw name, for log lines and for keying a refusal - never an identity.
function S.claimedName(player)
    local ok, name = pcall(function() return player:getUsername() end)
    return ok and type(name) == "string" and name or "?"
end

-- Server-side player list (LuaManager.java:4453-4463); the client-side getConnectedPlayers is
-- unavailable on a dedicated server (AGENTS.md API table).
-- The one loop every push and lookup goes through: fn(player, account) for each online player
-- with access, in engine order; returning true stops early.
function S.forEachOnline(fn)
    local players = getOnlinePlayers()
    if not players then return end
    for i = 0, players:size() - 1 do
        local p = players:get(i)
        local who = p and S.principal(p)
        if who and fn(p, who) == true then return end
    end
end

-- The raw name is compared first so unrelated players need no identity check.
function S.forAccount(account, visit)
    local players = getOnlinePlayers()
    if not players then return end
    for i = 0, players:size() - 1 do
        local p = players:get(i)
        local name = p and p:getUsername()
        if name ~= nil and (name == account or S.accountOf(name) == account) and S.principal(p) == account then
            if not visit then return p end
            visit(p)
        end
    end
end

-- Presence checks and single-item delivery need just one member, never a fan-out.
function S.onlinePlayer(account)
    return S.forAccount(account, nil)
end

-- The online player who IS this login name (this very character save), or nil. Recovery and
-- every scan that judges a save by its inventory must use this, never S.onlinePlayer: another
-- login of the same account carries another save.
function S.onlineLogin(login)
    local players = getOnlinePlayers()
    if not players then return nil end
    for i = 0, players:size() - 1 do
        local p = players:get(i)
        if p and p:getUsername() == login and S.login(p) == login then return p end
    end
    return nil
end

-- Every online seat as the engine lists it, verified or not: ECRecovery's per-tick first
-- sighting keys a session by the player object before any name is trusted (it asks S.login
-- itself before anything is written for a name).
function S.seats()
    return getOnlinePlayers()
end

-- Event callbacks can carry an object that has not joined the server yet.
function S.registered(player)
    local seats = S.seats()
    for i = 0, (seats and seats:size() or 0) - 1 do
        if seats:get(i) == player then return true end
    end
    return false
end

-- Push pattern (spec 19.2): a module that changes player-visible state pushes the fresh snapshot
-- itself - S.reply to one player, S.broadcast for a shared table, S.forEachOnline when every
-- player needs a per-player shaped copy (rewards.state, shop.list). Clients register
-- C.handlers[command] and re-render; there is no polling of mutable state.
function S.broadcast(command, args)
    S.forEachOnline(function(p) reply(p, command, args) end)
end

-- ---------- ModData root ----------

-- Every server start adds one line {epoch, loadedSeq, flagged} to this short history.
-- ModData only remembers epochs that reached a world save: an epoch that crashed before its
-- first save leaves no trace in the save, yet its receipts and events are already on disk. On
-- start every epoch in this file that ModData does not know about is a crashed one, and
-- everything it wrote above the seq it loaded from was rolled back (the companion derives the
-- same from the event stream, spec 4.2). `flagged` lists the crashed epochs that start already
-- reported: until a save lands, every restart rolls the same epochs back again, and the journal
-- must not repeat the epoch.rolledback line each time (seen live: 10 kill-restarts = 45 lines).
-- Kept in ECServer because it must run before ECExport initialises.
-- `n` counts starts: one more than the largest `n` already in the file, and server.started
-- carries the same number (S.startIndex). Trimming drops only the oldest lines and keeps their
-- numbers, so a reader can prove an epoch missing from this file is older than its first line
-- (trimmed) and not a lost line in between; old lines without `n` are pre-counter history.
-- `realm`: the world that start belongs to (lines from before 42.23 have none).
S.EPOCHS_FILE = "MinidoracatEconomy/epochs.json"
S.EPOCHS_KEEP = 60

-- The rows of an epochs.json, or nil when one is not what a start writes.
function S.epochRows(lines)
    local rows = {}
    for i, line in ipairs(lines) do
        local h = EC.jsonDecode(line)
        if type(h) ~= "table" or type(h.epoch) ~= "string" or h.epoch == ""
            or type(h.loadedSeq) ~= "number" or h.loadedSeq < 0 or h.loadedSeq ~= math.floor(h.loadedSeq)
            or (h.n ~= nil and (type(h.n) ~= "number" or h.n < 1 or h.n ~= math.floor(h.n)))
            or (h.flagged ~= nil and type(h.flagged) ~= "table") then return nil end
        for _, epoch in ipairs(h.flagged or {}) do if type(epoch) ~= "string" then return nil end end
        rows[i] = h
    end
    return rows
end

local function readEpochLines()
    if not EC.Storage.clear(S.EPOCHS_FILE) then return nil end
    local lines = EC.Storage.read(S.EPOCHS_FILE, 10000)
    if not lines or (#lines == 0 and EC.Storage.exists(S.EPOCHS_FILE) ~= false) then return nil end
    return S.epochRows(lines)
end

local function writeEpochLines(lines, mine)
    local append = #lines < S.EPOCHS_KEEP
    local rows = {}
    if not append then
        for i = #lines - math.floor(S.EPOCHS_KEEP / 2) + 1, #lines do
            rows[#rows + 1] = EC.jsonEncode(lines[i])
        end
    end
    rows[#rows + 1] = EC.jsonEncode(mine)
    return EC.Storage.commit(S.EPOCHS_FILE, rows, 10000, append, #lines)
end

-- Does the folder still hold this start's own records? Its owner may have put another one there since, or
-- none: then the engine answers with the 42.22 file of that name (here).
function S.ownFolder()
    if md == nil or not EC.Storage.here(S.EPOCHS_FILE) then return false end
    local lines = EC.Storage.read(S.EPOCHS_FILE, 10000)
    local newest = lines and #lines > 0 and EC.jsonDecode(lines[#lines])
    return type(newest) == "table" and newest.epoch == md.meta.epoch and newest.realm == md.meta.realmId
end

-- Is this the new half of a history that an earlier release cut in two, its old half taken away since?
-- A trim leaves 30 rows and more: fewer, and not from start 1 on, are such a half. A half that began with
-- a trim lists starts whose events and logins the new folder never held.
local function headless(rows)
    local first = rows[1]
    if not first or first.n == 1 or EC.Storage.exists("MinidoracatEconomy/migration.json") ~= false then return false end
    if #rows < S.EPOCHS_KEEP / 2 then return first.n ~= nil end
    local at = tonumber(first.epoch)
    if not at or EC.Storage.exists("MinidoracatEconomy/events-" .. EC.dayKey(at) .. ".json") ~= false then return false end
    local logins = EC.Storage.read("MinidoracatEconomy/identity/bindings.json", 1000000)
    local row = logins and logins[1] and EC.jsonDecode(logins[1])
    return logins ~= nil and (#logins == 0 or type(row) == "table" and (tonumber(row.at) or 0) > at)
end

-- Rollback points of epochs the bounded history has let go, `epoch -> loadedSeq`, oldest dropped
-- first past this many. Only S.claimVerdict reads it (see there).
S.EPOCH_ARCHIVE_MAX = 1000

-- The archive keeps its newest S.EPOCH_ARCHIVE_MAX epochs. A stamp a test or an older build
-- wrote with a non-numeric epoch counts as the oldest.
local function trimArchive(archive)
    local count = EC.countKeys(archive)
    while count > S.EPOCH_ARCHIVE_MAX do
        local oldest, oldestAt = nil, nil
        for epoch in pairs(archive) do
            local at = tonumber(epoch) or 0
            if oldestAt == nil or at < oldestAt then oldest, oldestAt = epoch, at end
        end
        archive[oldest], count = nil, count - 1
    end
end

-- Returns the root table; creates the meta block on first run. `seq` survives restarts (it is
-- part of the saved table); `loadedSeq` is the rollback point of this process; `epoch` is new
-- for every start so ids from a rolled-back branch never collide (spec 19.7 rule four).
-- nil when Economy must stay off; S.off then says why.
function S.initModData()
    if not S.AUTHORITY then return nil end      -- off already; S.off keeps its reason
    md, S.off = nil, nil
    local startedAt = EC.now()                  -- before the 42.22 files are brought over, which may take a while
    local root = ModData.getOrCreate(EC.MODDATA_KEY)
    local fileLines
    -- Every start writes its epoch to the file before the world may keep it. A world whose last start
    -- the file does not know belongs to other files: the folder was lost, swapped, or 42.22 ran again.
    -- `...`: the paths about to be copied from the 42.22 tree, if any, and the rows the file will hold when
    -- they are not in one file yet. Returns nil or why not.
    local function mismatch(...)
        local moving, joined = ...
        fileLines = joined or readEpochLines()
        if not fileLines then
            EC.log(S.EPOCHS_FILE .. " is unreadable or incomplete; look at " .. S.EPOCHS_FILE .. ".pending.json too")
            return "unknown"
        end
        local seen = type(root.meta) == "table" and root.meta.epoch
        -- A world Economy has never been saved in takes no 42.22 history another world left behind.
        if not tonumber(seen) then return EC.Storage.foreign(moving, fileLines) end
        local oldest, realm
        for _, h in ipairs(fileLines) do
            if h.epoch == seen then return nil end
            local n = tonumber(h.epoch)
            if n and (not oldest or n < oldest) then oldest = n end
            realm = h.realm or realm
        end
        -- A trimmed file has forgotten its first starts: an older save of this world, or a long
        -- run of starts that crashed before a save. An age alone would fit any world.
        local trimmed = fileLines[1] and (fileLines[1].n or 1) > 1
        if trimmed and oldest and tonumber(seen) < oldest and realm and realm == root.meta.realmId then return nil end
        EC.log(S.EPOCHS_FILE .. " does not know this world's last start " .. seen)
        return "files"
    end
    local ok, state = pcall(EC.Storage.state)
    local carry = state == "old" or state == "both"
    local why = not ok and "unknown" or state ~= "ready" and not carry and state or nil
    if ok and carry then
        local ran, done = pcall(EC.Storage.migrate, root, function(paths, joined)
            why = mismatch(paths, joined)
            return why == nil
        end)
        if not ran then EC.log("migration failed: " .. tostring(done)) end
        if not why and not (ran and done) then
            -- a pause marker set meanwhile says so; everything else is the copy's own failure
            ok, state = pcall(EC.Storage.state)
            why = ok and state ~= "old" and state ~= "ready" and state or "migration"
        end
    end
    why = why or mismatch()
    if why then turnOff(why); return nil end
    if headless(fileLines) then
        EC.log("WARNING: the records from before 42.23 (Lua/MinidoracatEconomy) are missing: the files here do not reach back to the first start " .. S.EPOCHS_FILE .. " lists."
            .. " Economy runs, but shop prices and the item list may be back at their defaults, and reserved login names may be forgotten."
            .. " To bring them back, stop the server, put that folder back and restart; the two are joined (README, 42.23 storage section)")
    end
    -- A new process has confirmed nothing yet, and neither has a harness restart.
    durableSeq, durableAt, durableState, durablePolledAt, durableConfirmed = nil, nil, "idle", 0, false
    local prevMeta = type(root.meta) == "table" and root.meta or {}
    local prevSeq = type(prevMeta.seq) == "number" and prevMeta.seq or 0
    world = newWorldWatch()
    -- Epoch history: which seq each previous epoch was loaded back to. A receipt line from epoch E
    -- with seq > history[E].loadedSeq was rolled back (spec 19.6). Bounded to the last 20 starts.
    local history = {}
    if type(prevMeta.history) == "table" then
        for i, h in ipairs(prevMeta.history) do history[i] = h end
    end
    if type(prevMeta.epoch) == "string" then
        history[#history + 1] = { epoch = prevMeta.epoch, loadedSeq = prevSeq }
    end
    local known = {}
    local oldestRemembered = nil
    for _, h in ipairs(history) do
        known[h.epoch] = true
        local n = tonumber(h.epoch)
        if n and (oldestRemembered == nil or n < oldestRemembered) then oldestRemembered = n end
    end
    local reported = {}
    for _, h in ipairs(fileLines) do
        for _, e in ipairs(h.flagged or {}) do reported[e] = true end
    end
    S.crashedEpochs = {}   -- newly discovered this start; ECExport writes one epoch.rolledback line each
    local flagged = {}
    for _, h in ipairs(fileLines) do
        -- Unknown to ModData and newer than the oldest epoch it still remembers: it crashed before
        -- its first save. Older unknown lines are epochs the bounded history has simply forgotten.
        local n = tonumber(h.epoch)
        if not known[h.epoch] and (oldestRemembered == nil or (n and n > oldestRemembered)) then
            known[h.epoch] = true
            history[#history + 1] = { epoch = h.epoch, loadedSeq = h.loadedSeq }
            if not reported[h.epoch] then
                S.crashedEpochs[#S.crashedEpochs + 1] = h
                flagged[#flagged + 1] = h.epoch
            end
        end
    end
    local lastN = 0
    for _, h in ipairs(fileLines) do
        if h.n and h.n > lastN then lastN = h.n end
    end
    local epoch = tostring(EC.now())
    local realmId = type(prevMeta.realmId) == "string" and prevMeta.realmId or ("realm-" .. epoch)
    local mine = { epoch = epoch, loadedSeq = prevSeq, n = lastN + 1, flagged = #flagged > 0 and flagged or nil, realm = realmId }
    if not writeEpochLines(fileLines, mine) then
        EC.log(S.EPOCHS_FILE .. " cannot be written")
        turnOff("unknown")
        return nil
    end
    S.startIndex = mine.n
    md = root
    md.schemaVersion = md.schemaVersion or EC.SCHEMA_VERSION
    EC.sortSafe(history, function(a, b) return (tonumber(a.epoch) or 0) < (tonumber(b.epoch) or 0) end)
    -- What leaves the history is still a fact about that epoch: it moves to the archive, which
    -- answers for delivery stamps only (S.claimVerdict).
    local archive = type(prevMeta.archive) == "table" and prevMeta.archive or {}
    while #history > 20 do
        local gone = table.remove(history, 1)
        local loaded = tonumber(gone.loadedSeq)
        if type(gone.epoch) == "string" and loaded ~= nil then archive[gone.epoch] = loaded end
    end
    trimArchive(archive)
    md.meta = {
        realmId = realmId,
        epoch = epoch,
        seq = prevSeq,
        loadedSeq = prevSeq,
        startedAt = startedAt,
        history = history,
        archive = archive,
    }
    return md
end

-- ---------- durable watermark (companion) ----------

-- Global ModData only reaches the disk in QueuedSaveAll (ServerMap.java:409) and there is no
-- save-finished event, and inferring a save from a clock would be a guess about other people's
-- assets. The companion already parses the save's global_mod_data.bin for its own reconciliation;
-- once it has fully parsed a stable one it writes the seq it found there to this file. Every
-- record of that epoch stamped seq <= that seq is therefore inside a save on disk. This is the
-- strong watermark: the only one paid entitlements, delivery stamps and the removal of stale
-- copies accept (S.epochVerdict, S.claimVerdict), and the one thing the epoch history alone can
-- never say about the running epoch. Without a companion, or with one that stopped confirming
-- the saves the world file sees (see worldGate), the transfer side clears on the weaker world-file
-- watermark below (S.worldSaved) without a restart; the rest still waits for a companion marker
-- or a restart.
--
-- One line, {realmId, epoch, seq, ts}, under the same Lua cache root as our own exports: a local
-- companion file a client cannot reach. No client command may ever report a watermark, and this
-- file is only trusted for the realm and the epoch it names.
S.DURABLE_FILE = "MinidoracatEconomy/durable.json"
S.DURABLE_POLL_MS = 60000
S.DURABLE_MAX_LINES = 4                 -- one line and its newline; anything longer is not this file
S.DURABLE_MAX_CHARS = 512

local function finiteInt(v)
    -- NaN fails the floor equality, +inf fails the upper bound, -inf and negatives fail >= 0.
    return type(v) == "number" and v == math.floor(v) and v >= 0 and v < math.huge
end

-- fn(source, seq) runs, each inside pcall, every time a watermark of this uptime moves up:
-- source "companion" (S.durableStatus().seq) or "world" (the weak watermark behind S.worldSaved,
-- told only when it is believed and moves, which may be the first poll after the source became
-- believed).
local watermarkListeners = {}
function S.onWatermark(fn)
    watermarkListeners[#watermarkListeners + 1] = fn
end

local function notifyWatermark(source, seq)
    for _, fn in ipairs(watermarkListeners) do
        local ok, err = pcall(fn, source, seq)
        if not ok then EC.log("watermark listener failed: " .. tostring(err)) end
    end
end

-- Text of the marker, or nil plus the status saying why. "missing" stays distinct from
-- "unreadable": getFileReader catches IOException in Java and returns nil even for a file that
-- exists (LuaManager.java:5949-5960) while cacheFileExists shares the same Lua cache root
-- (:5541-5549), so a file that cannot be opened must never be reported as "nothing was written".
local function readDurableText()
    local reader = nil
    local ok = pcall(function() reader = getFileReader(S.DURABLE_FILE, false) end)
    if not ok or not reader then
        local checked, exists = pcall(cacheFileExists, S.DURABLE_FILE)
        if checked and exists == false then return nil, "missing" end
        return nil, "unreadable"
    end
    local parts = {}
    local readOk = pcall(function()
        for _ = 1, S.DURABLE_MAX_LINES do
            local line = EC.Storage.line(reader:readLine())
            if line == nil then return end
            parts[#parts + 1] = line
        end
        if EC.Storage.line(reader:readLine()) ~= nil then error("marker has too many lines") end
    end)
    pcall(function() reader:close() end)
    if not readOk then return nil, "unreadable" end
    local text = table.concat(parts, "\n")
    if text == "" then return nil, "unreadable" end
    if #text > S.DURABLE_MAX_CHARS then return nil, "malformed" end
    return text
end

-- Reads the marker at most once per S.DURABLE_POLL_MS; `force` skips the throttle (once at start,
-- and before the world file stands in for it). A marker that fails any check is discarded and the
-- watermark already confirmed during this uptime stays exactly as it was: the worst a truncated,
-- foreign or stale file can do is stop the watermark from advancing. The tick calls this directly:
-- it needs no status table built.
local function readDurable(force)
    if md == nil then return end
    local now = EC.now()
    local since = now - durablePolledAt
    -- a clock set back must not stop the reads until it passes the old time again
    if not force and since >= 0 and since < S.DURABLE_POLL_MS then return end
    durablePolledAt = now
    local text, why = readDurableText()
    if text == nil then
        durableState = why
        return
    end
    local doc = EC.jsonDecode(text)
    if type(doc) ~= "table" or type(doc.realmId) ~= "string" or type(doc.epoch) ~= "string"
        or not finiteInt(doc.seq) or not finiteInt(doc.ts) then
        durableState = "malformed"
    elseif doc.realmId ~= md.meta.realmId then
        durableState = "foreign_realm"
    elseif doc.epoch ~= md.meta.epoch then
        -- a marker for an earlier epoch describes an earlier save; this epoch is not in it
        durableState = "other_epoch"
    elseif doc.seq > md.meta.seq then
        durableState = "above_seq"
    elseif durableSeq ~= nil and doc.seq < durableSeq then
        durableState = "regressed"
    else
        local advanced = durableSeq == nil or doc.seq > durableSeq
        durableSeq = doc.seq
        durableAt = now
        durableState = "confirmed"
        durableConfirmed = true
        if advanced then notifyWatermark("companion", durableSeq) end
    end
end

-- readDurable above, then S.durableStatus().
function S.pollDurable(force)
    readDurable(force)
    return S.durableStatus()
end

-- ---------- world save watch (no companion) ----------

-- Without a companion nothing reads the save's content. What Lua can see is the minute the save's
-- global_mod_data.bin was last written (getLastPlayedDate, LuaManager.java:7994-8008) and whether
-- a file exists in the save directory (checkSaveFileExists, :5533-5539). GlobalModData.save()
-- writes global_mod_data.tmp, copies it over the .bin and only then deletes the tmp
-- (GlobalModData.java:218-272), all on the main thread between two ticks. So a .bin minute past
-- the one read at the previous valid reading, with no tmp left, means a complete save of the whole
-- table ran after that reading: every seq issued before it is in that save. It trusts that
-- nothing else writes the file while the server runs, which is weaker than the companion's parsed
-- content, so it only answers S.worldSaved (the transfer side). S.epochVerdict, S.claimVerdict and
-- S.durableStatus().seq keep meaning the companion's watermark alone.
S.WORLD_POLL_MS = 15000                 -- its own throttle: a confirmation lags one reading behind
S.COMPANION_GRACE_MS = 600000           -- a marker not accepted, or behind a world save: wait this long after that save
S.WORLD_SKIP_MAX = 3                    -- saves in a row without this start's epochs.json line before the watch stops
S.WORLD_SAVE_FILE = "global_mod_data.bin"
S.WORLD_SAVE_TMP = "global_mod_data.tmp"

local function emitEvent(type_, fields)
    if S.Export then pcall(S.Export.emit, type_, fields) end
end

-- The "dd/MM/yyyy HH:mm" ending the stamp (its prefix is a translated label) as one comparable
-- number, or nil: "???" (no file), a year before 2000 (lastModified failed and gave 0), or text
-- that does not parse.
local function stampMinute(stamp)
    if type(stamp) ~= "string" then return nil end
    local d, mo, y, h, mi = string.match(stamp, "(%d%d)/(%d%d)/(%d%d%d%d) (%d%d):(%d%d)$")
    if not d then return nil end
    d, mo, y, h, mi = tonumber(d), tonumber(mo), tonumber(y), tonumber(h), tonumber(mi)
    if y < 2000 or mo < 1 or mo > 12 or d < 1 or d > 31 or h > 23 or mi > 59 then return nil end
    return (((y * 12 + mo - 1) * 31 + d - 1) * 24 + h) * 60 + mi
end

local function disableWorld(reason)
    if world.disabled then return end
    world.disabled = reason
    EC.log("world save watch: no save confirmations this uptime (" .. reason .. ")")
    emitEvent("worldSave.disabled", { reason = reason })
end

-- The .bin under the saves root: the last two parts of the current save directory, which is
-- always <saves root>/<mode>/<world> (ZomboidFileSystem.java:135-150). Checked once per uptime:
-- the save directory and the stamp must agree on whether that file exists, else the path names
-- some other file. Returns nil or why the watch stops.
local function locateWorldSave()
    local ok, dir = pcall(getCurrentSaveName)
    local mode, name = nil, nil
    if ok and type(dir) == "string" then mode, name = string.match(dir, "([^/\\]+)[/\\]+([^/\\]+)[/\\]*$") end
    if not name then return "path_unknown" end
    world.rel = mode .. "/" .. name .. "/" .. S.WORLD_SAVE_FILE
    local okB, bin = pcall(checkSaveFileExists, S.WORLD_SAVE_FILE)
    local okS, stamp = pcall(getLastPlayedDate, world.rel)
    if not okB or not okS or type(stamp) ~= "string" then return "path_unknown" end
    if (bin == true) ~= (string.sub(stamp, -3) ~= "???") then return "path_mismatch" end
    return nil
end

-- Before a save confirms anything: the ModData root must still be the table this process
-- writes, and no process started after this one may have registered in epochs.json (a second
-- server on the same save directory writes the same files). "After" is the start count `n`, not
-- the epoch: an epoch is the clock at start, and a clock set back between two starts would order
-- them the wrong way. The same `n` on another epoch is two processes started at once; a line
-- without `n` predates the counter and says nothing. "skip" = this start's own line is not there,
-- so the file says nothing either way.
local function saveTrusted()
    local ok, root = pcall(ModData.get, EC.MODDATA_KEY)
    if not ok or root ~= md then return "root_replaced" end
    local seen = false
    local lines = readEpochLines()
    if not lines then return "skip" end
    for _, h in ipairs(lines) do
        if h.epoch == md.meta.epoch then
            seen = true
        elseif h.n ~= nil and S.startIndex ~= nil and h.n >= S.startIndex then
            return "newer_epoch"
        end
    end
    return seen and "ok" or "skip"
end

-- One reading. Invalid (no .bin, an unparsable stamp, a failed call, a tmp probe that answered
-- neither true nor false: a Java error inside it comes back as no value): nothing changes. Valid:
-- a later minute without a tmp is a save seen, and confirms the seq of the previous reading;
-- every valid reading then becomes the new base. A tmp (a save failed or still being copied)
-- confirms nothing, an earlier minute (the clock went back, e.g. a daylight-saving fall-back)
-- neither, and the first valid reading of an uptime only sets the base: a new world needs its
-- .bin to appear and then move once more.
local function observeWorldSave(now, gap)
    world.sound = false
    if world.path == nil then
        local why = locateWorldSave()
        world.path = why or "ok"
        if why then disableWorld(why) end
    end
    if world.path ~= "ok" then return end
    local okB, bin = pcall(checkSaveFileExists, S.WORLD_SAVE_FILE)
    local okS, stamp = pcall(getLastPlayedDate, world.rel)
    local okT, tmp = pcall(checkSaveFileExists, S.WORLD_SAVE_TMP)
    local minute = okB and bin == true and okS and okT and type(tmp) == "boolean" and stampMinute(stamp) or nil
    if minute == nil then return end
    world.sound = not tmp
    local base = world.baseMin
    if base ~= nil and tmp ~= true and minute > base then
        world.saves = world.saves + 1
        world.firstSaveAt = world.firstSaveAt or now
        -- A save the assist asked for is no sample of a schedule of the server's own. Nor is the
        -- first one after its value left the engine unseen: the engine does not withdraw a save
        -- it already queued (ServerMap.java:527-539, e.g. behind a backup still running).
        local asked = world.assist == "set" or world.assistLoose == true
        world.assistLoose = nil
        if not asked then
            if world.paceAt ~= nil and (world.saveGapMax == nil or now - world.paceAt > world.saveGapMax) then
                world.saveGapMax = now - world.paceAt
            end
            world.paceAt = now
        end
        world.lastSaveAt = now
        -- the longest tick gap of the window the save was seen in: an estimate, the save may not
        -- be what caused it
        if world.stallMax == nil or gap > world.stallMax then world.stallMax, world.stallAssist = gap, asked or nil end
        local trust = world.disabled == nil and saveTrusted() or nil
        -- one unreadable epochs.json is not a missing line: only saves in a row stop the watch
        world.skipRun = trust == "skip" and world.skipRun + 1 or 0
        if trust == "root_replaced" or trust == "newer_epoch" then
            disableWorld(trust)
        elseif trust == "skip" and world.skipRun >= S.WORLD_SKIP_MAX then
            disableWorld("journal_missing")
        elseif trust == "ok" then
            if world.seq == nil or world.baseSeq > world.seq then
                world.seq, world.seqAt, world.seqSaves = world.baseSeq, now, 1
            else
                world.seqSaves = world.seqSaves + 1
            end
            -- a companion that confirmed this uptime but has not reached what this save confirmed
            if durableConfirmed and durableSeq ~= nil and world.seq > durableSeq then
                if world.lagSeq == nil then
                    world.lagSeq, world.lagAt, world.lagSaves = world.seq, now, 1
                else
                    world.lagSaves = world.lagSaves + 1
                end
            end
        end
    elseif base ~= nil and tmp ~= true and minute < base then
        emitEvent("worldSave.clockBack", {})
    end
    world.baseMin, world.baseSeq = minute, md.meta.seq
end

-- The companion reached the point it lagged behind: a stand-in ends, and the lag starts over at
-- what the world file confirmed since, if the companion is behind that too (with that point's own
-- time and saves), else it is gone.
local function settleLag()
    if world.lagSeq == nil or durableSeq == nil or durableSeq < world.lagSeq then return end
    if world.lagOn then
        EC.log("world save watch: the companion marker reached seq " .. tostring(durableSeq) .. " and confirms transfers again")
        emitEvent("worldSave.companion", { action = "back", companionSeq = durableSeq })
    end
    if world.seq ~= nil and world.seq > durableSeq then
        world.lagSeq, world.lagAt, world.lagSaves, world.lagOn = world.seq, world.seqAt, world.seqSaves, nil
    else
        world.lagSeq, world.lagAt, world.lagSaves, world.lagOn = nil, nil, nil, nil
    end
end

-- ---------- world save assist ----------

-- An engine left at SaveWorldEveryMinutes = 0 (its default, ServerOptions.java:81) never saves
-- the world while it runs, so transfers waiting on a save would wait for a restart. The transfer
-- side asks for a save when a player's open receipts or the receipt table get near their bounds,
-- or a transfer of this server's own is refused until a save judges it (S.needWorldSave). The
-- request is the seq it was made at and stays open until a save confirmation reaches that seq,
-- the companion's or the world file's: a save seen that did not reach it (written before the
-- transfer, or not believed yet: the grace of a marker never accepted this uptime, a companion
-- that fell behind) ends nothing. With a request open, the engine at 0 and no world save seen for
-- WorldSaveAssistMinutes since the start or the last save, the runtime value is set to that many
-- minutes. The engine queues a save once its clock passes the last timed save (or the start) by
-- that much (ServerMap.java:527-534) and writes it at once unless a backup is running
-- (ServerMap.java:537-540); the first save seen after that gets the engine its original value
-- back in the same poll ("idle" again). One step is one save: a request still open asks again
-- once the option's minutes passed since that save, so while nothing confirms (a tmp left beside
-- the .bin) the assist saves on the option's timer, as an engine with that value would. A refused
-- put-back keeps "set", is logged once and tried at every poll; while no save shows up the engine
-- keeps the value and saves on that timer. An engine with a positive value is never touched: it
-- saves on its own schedule. A server saving some other way (a scheduled `save` command) is
-- asked only when a request is open and its
-- saves are further apart than the option's minutes. While the engine still holds the value set
-- here, the option turned to another number of minutes is followed and the option turned 0 brings
-- the original value back. Once the engine is read with any other value (0: "reverted", another
-- number: "external") the assist lets go for the uptime and never takes it back, even if the value
-- later matches again. The option at 0 after that (or the restore itself) clears what was done, so
-- turning the option on again starts over. The economy's own option page asks at once
-- (S.worldAssistNow), so an off and on between two polls counts; the sandbox file is only read by
-- the poll. While the watch is disabled (no save can be seen, or none believed) nothing new is set
-- ("unavailable") and the option is not followed; a value set before is still put back, at the
-- next save seen or by the option. A first write the engine refuses is logged once and not retried
-- until the option is off and on again; a refused follow or put-back is tried again at every poll
-- and logged once. Any later server option change writes the runtime values into the server ini
-- (ServerOptions.java:363-371), this one included.
S.WORLD_OVERDUE = 3                     -- engine save periods without a save seen before its timer stops counting

-- world.engine, with the time it turned positive: where the wait for its first save starts.
local function noteEngine(value, now)
    local positive = type(value) == "number" and value > 0
    if not positive then
        world.engineSince = nil
    elseif world.engineSince == nil then
        world.engineSince = now
    end
    world.engine = value
end

-- An engine that saves on a timer does so whether anyone is online or not (GameServer.java:1142,
-- ServerMap.java:527-534). When no save was seen for S.WORLD_OVERDUE of its periods the watch is
-- not seeing them: a tmp file left behind, a file time that reads as nothing, a save that failed.
local function engineOverdue(now)
    if world.engineSince == nil then return false end
    local since = world.engineSince
    if world.lastSaveAt ~= nil and world.lastSaveAt > since then since = world.lastSaveAt end
    return now - since > S.WORLD_OVERDUE * world.engine * 60000
end

local function saveEveryOption()
    local ok, opt = pcall(function() return getServerOptions():getOptionByName("SaveWorldEveryMinutes") end)
    return ok and opt or nil
end

local function assistWorldSave(now)
    local w, opt = world, saveEveryOption()
    -- the request ends once a save confirmation, the companion's or the world file's, reaches it
    if w.need ~= nil and ((durableSeq ~= nil and w.need <= durableSeq) or (w.trusted ~= nil and w.need <= w.trusted)) then
        w.need = nil
    end
    local ok, cur = false, nil
    if opt then ok, cur = pcall(function() return opt:getValue() end) end
    cur = ok and type(cur) == "number" and cur or nil
    noteEngine(cur, now)
    local want = EC.sandbox("WorldSaveAssistMinutes", 10)
    if w.assistTo ~= nil then
        local done = false
        if w.assist == "set" and cur ~= nil and cur ~= w.assistTo then
            w.assist, w.assistLoose = cur == 0 and "reverted" or "external", w.saves == w.assistSaves or nil
        elseif w.assist == "set" and want <= 0 and cur == w.assistTo then
            if pcall(function() opt:setValue(w.assistFrom) end) then
                w.assist, w.assistCleared, w.assistLoose = "restored", true, w.saves == w.assistSaves or nil
                noteEngine(w.assistFrom, now)
                EC.log("SaveWorldEveryMinutes set back from " .. tostring(w.assistTo) .. " to "
                    .. tostring(w.assistFrom) .. ": sandbox option WorldSaveAssistMinutes is 0")
                emitEvent("worldSave.assist", { action = "restored", from = w.assistTo, to = w.assistFrom })
            elseif not w.restoreFailed then
                w.restoreFailed = true
                EC.log("SaveWorldEveryMinutes could not be set back from " .. tostring(w.assistTo) .. " to "
                    .. tostring(w.assistFrom) .. ": the engine refused the write")
            end
        elseif w.assist == "set" and cur == w.assistTo and w.saves > w.assistSaves then
            -- the save asked for was seen: the engine goes back to what it had
            if pcall(function() opt:setValue(w.assistFrom) end) then
                EC.log("SaveWorldEveryMinutes set back from " .. tostring(w.assistTo) .. " to "
                    .. tostring(w.assistFrom) .. ": the world save it was set for was seen")
                emitEvent("worldSave.assist", { action = "done", from = w.assistTo, to = w.assistFrom })
                noteEngine(w.assistFrom, now)
                cur, done = w.assistFrom, true
                w.assistFrom, w.assistTo, w.assistSaves, w.restoreFailed, w.changeFailed = nil, nil, nil, nil, nil
            elseif not w.restoreFailed then
                w.restoreFailed = true
                EC.log("SaveWorldEveryMinutes could not be set back from " .. tostring(w.assistTo) .. " to "
                    .. tostring(w.assistFrom) .. ": the engine refused the write")
            end
        elseif w.assist == "set" and want > 0 and want ~= w.assistTo and cur == w.assistTo and not w.disabled then
            if pcall(function() opt:setValue(want) end) then
                EC.log("SaveWorldEveryMinutes changed from " .. tostring(w.assistTo) .. " to " .. tostring(want)
                    .. " until the next world save: sandbox option WorldSaveAssistMinutes changed")
                emitEvent("worldSave.assist", { action = "changed", from = w.assistTo, to = want })
                w.assistTo = want
                noteEngine(want, now)
            elseif not w.changeFailed then
                w.changeFailed = true
                EC.log("SaveWorldEveryMinutes could not be changed from " .. tostring(w.assistTo) .. " to "
                    .. tostring(want) .. ": the engine refused the write")
            end
        end
        if not done then
            -- the option off after someone undid or replaced the value: nothing of the assist is left
            if w.assist ~= "set" and want <= 0 then
                w.assistCleared = true
                if w.assist ~= "restored" then w.assist = "off" end
            end
            if not (w.assistCleared and want > 0) then return end
            w.assistFrom, w.assistTo, w.assistSaves, w.assistCleared, w.restoreFailed, w.changeFailed = nil, nil, nil, nil, nil, nil
        end
    end
    if want <= 0 then w.assist, w.setFailed = "off", nil; return end
    if cur == nil or w.disabled or w.setFailed then w.assist = "unavailable"; return end
    w.assist = "idle"
    if cur ~= 0 or w.need == nil or now - (w.lastSaveAt or w.startedAt) < want * 60000 then return end
    if not pcall(function() opt:setValue(want) end) then
        w.assist, w.setFailed = "unavailable", true
        EC.log("SaveWorldEveryMinutes could not be set to " .. tostring(want)
            .. ": the engine refused the write; not tried again until sandbox option WorldSaveAssistMinutes is turned off and on")
        return
    end
    w.assistFrom, w.assistTo, w.assist, w.assistSaves = cur, want, "set", w.saves
    w.assistCount = (w.assistCount or 0) + 1
    noteEngine(want, now)
    EC.log("SaveWorldEveryMinutes was " .. tostring(cur) .. ", set to " .. tostring(want)
        .. " until the next world save by sandbox option WorldSaveAssistMinutes: transfers are waiting on a save and none was seen")
    emitEvent("worldSave.assist", { action = "set", from = cur, to = want })
end

-- An accepted companion marker that stays behind a point the world file confirmed, for 2 believed
-- saves and S.COMPANION_GRACE_MS since that point: the companion stopped (its file gone or invalid
-- counts the same). A companion that confirms every save late but reaches each point within the
-- grace never matches.
local function lagDue(now)
    return world.lagSeq ~= nil and not world.lagOn and world.disabled == nil and world.lagSaves >= 2
        and now - world.lagAt >= S.COMPANION_GRACE_MS
end

-- The world file stands in for a companion marker accepted this uptime (lagOn, decided in
-- S.pollWorldSave). Reads durableSeq itself, so a marker accepted since the last poll ends it at
-- once; the clock only starts a stand-in, a clock set back never ends one.
local function companionLags()
    return world.lagOn == true and durableSeq ~= nil and durableSeq < world.lagSeq
end

-- Whether the world-file watermark may move right now, and why not:
--   "active"    - no marker file at all: believed at once; "companion_stale": a marker exists but
--                 was never accepted this uptime, believed after the grace below, or one accepted
--                 this uptime lags behind the world file (companionLags) and is believed until the
--                 companion catches up (transfers clear on world saves while delivery stamps and
--                 paid entitlements still wait on the marker). That lagging marker removed (the
--                 companion never deletes it, so someone took it away): believed with no reason,
--                 as a server that no longer runs a companion
--   "waiting"   - "companion_grace": a marker exists but was never accepted this uptime; believed
--                 once 2 saves were seen and S.COMPANION_GRACE_MS passed since the first one;
--                 "companion_unpolled": the marker was not read yet
--   "companion" - the companion's marker was accepted this uptime and keeps up: the world file
--                 moves nothing; what it confirmed before stays
--   "disabled"  - "path_unknown", "path_mismatch", "root_replaced", "newer_epoch" or
--                 "journal_missing" (this start's epochs.json line missing for S.WORLD_SKIP_MAX saves)
local function worldGate(now)
    if world.disabled then return "disabled", world.disabled end
    if durableConfirmed then
        if companionLags() then return "active", durableState ~= "missing" and "companion_stale" or nil end
        return "companion", nil
    end
    if durableState == "missing" then return "active", nil end
    if durableState == "idle" then return "waiting", "companion_unpolled" end
    if world.saves >= 2 and now - world.firstSaveAt >= S.COMPANION_GRACE_MS then return "active", "companion_stale" end
    return "waiting", "companion_grace"
end

-- One reading and what follows from it, unthrottled. Observing always runs, companion or not; the
-- weak watermark only takes what was confirmed while the source is believed, so a source that
-- becomes believed later (the companion grace over, the marker found missing, an accepted
-- companion falling behind) moves it at the next sound reading (the .bin seen, no tmp beside it)
-- without waiting for another save.
local function readWorldSave(now)
    world.polledAt = now
    local gap = world.gapMax
    world.gapMax = 0
    settleLag()
    -- the stand-in starts here, once per point, on a marker read again: the throttled read may be
    -- S.DURABLE_POLL_MS old and the companion may have reached the point since. A lag already due
    -- is read and settled before this poll's own save is counted: counted first, the save would
    -- go to the point the companion did reach and replace the newer one it has not
    local read = lagDue(now)
    if read then readDurable(true); settleLag() end
    observeWorldSave(now, gap)
    if lagDue(now) then
        if not read then readDurable(true); settleLag() end
        if lagDue(now) then
            world.lagOn = true
            EC.log("world save watch: the companion marker stays at seq " .. tostring(durableSeq) .. ", behind seq "
                .. tostring(world.lagSeq) .. " the world file confirmed: transfers clear on world saves until it catches up")
            emitEvent("worldSave.companion", { action = "behind", companionSeq = durableSeq, worldSeq = world.lagSeq })
        end
    end
    -- nothing new is confirmed on a reading that could not see the .bin or saw a tmp beside it:
    -- the save on disk may not be the one that confirmed it any more
    if world.sound and world.seq ~= nil and (world.trusted == nil or world.seq > world.trusted) and (worldGate(now)) == "active" then
        world.trusted = world.seq
        notifyWatermark("world", world.trusted)
    end
    assistWorldSave(now)
    -- said once per stretch; S.durableStatus().world.expected turns false with it on its own
    local late = world.disabled == nil and engineOverdue(now)
    if late and not world.overdueLogged then
        EC.log("SaveWorldEveryMinutes is " .. tostring(world.engine) .. " but no completed world save was seen for more than "
            .. tostring(S.WORLD_OVERDUE * world.engine) .. " minutes: the world save file is not showing them")
    end
    world.overdueLogged = late or nil
end

-- Throttled by S.WORLD_POLL_MS on its own; every call (every tick) also measures the tick gap.
function S.pollWorldSave()
    if md == nil then return end
    local now = EC.now()
    if world.tickAt ~= nil and now - world.tickAt > world.gapMax then world.gapMax = now - world.tickAt end
    world.tickAt = now
    local since = now - world.polledAt
    if since >= 0 and since < S.WORLD_POLL_MS then return end
    readWorldSave(now)
end

-- The assist decision at once, for the economy's own option page (ECConfig C.setOption): an
-- option turned off and on again between two polls would otherwise never be seen at 0. A whole
-- reading, not the decision alone: a save or transfers since the last poll are in the base before
-- the engine is asked, so the save asked for confirms them.
function S.worldAssistNow()
    if md == nil then return end
    readWorldSave(EC.now())
end

-- The transfer side asks for a world save (ECRecovery: a player's unconfirmed transfers or the
-- receipt table near their bounds, or a transfer of this server's own refused until a save judges
-- it). The request is a seq, the receipt's own that waits (the running seq when the whole table
-- does): everything waiting was issued at or below it. Several requests keep the newest. Kept
-- until a save confirmation reaches it; the assist acts on it at its next decision.
function S.needWorldSave(seq)
    if md == nil or not finiteInt(seq) then return end
    if world.need == nil or seq > world.need then world.need = seq end
end

-- True when a record stamped (epoch, seq) is inside a world save by the world file's word: the
-- running epoch, at or below the weak watermark. Once believed, a prefix stays believed for the
-- uptime: pending records and replays were already dropped on its word, so a source that stops
-- being believed later (a marker accepted, the grace started over, the watch disabled) only stops
-- the watermark from moving. The only entry to the weak watermark; everything else keeps asking
-- S.epochVerdict.
function S.worldSaved(epoch, seq)
    return md ~= nil and world.trusted ~= nil and epoch == md.meta.epoch and finiteInt(seq) and seq <= world.trusted
end

-- Whether the next world save can be counted on: the engine saves on a timer and its saves are
-- showing up (engineOverdue), the assist set it or is armed (a transfer of this server's own that
-- has to wait on a save asks it for one, S.needWorldSave), or saves the assist did not ask for
-- were seen at a pace (two or more) and the last one is not overdue by twice the longest gap
-- between them. One save alone proves nothing: it may have been a single manual `save`.
local function saveExpected(now)
    if world.engineSince ~= nil then return not engineOverdue(now) end
    if world.assist == "idle" or world.assist == "set" then return true end
    return world.saveGapMax ~= nil and now - world.paceAt <= 2 * world.saveGapMax
end

-- S.durableStatus().world:
--   state, reason   worldGate above
--   seq             the weak watermark behind S.worldSaved (nil until a believed save confirmed one)
--   saves           world saves seen this uptime; sinceSaveMs: since the last one (nil if none)
--   expected        saveExpected above
--   lag             true while the world file stands in and the companion has not caught up, kept
--                   once the watch is disabled (state no longer says it): nothing confirms then
--   stallMaxMs      the longest tick gap of the poll windows a save was seen in (nil if none): an
--                   estimate of the stall a save causes, which something else may have caused;
--                   stallAssist: true when the assist had asked for the save of that window
--   assist          "idle" (armed, waits for a save request; an engine that saves on its own
--                   timer is never asked), "set" (set the engine from
--                   assistFrom to assistMinutes until the next save is seen, following the option
--                   while the engine keeps that value), "reverted" (set, then someone put the engine
--                   back to 0), "external" (set, then someone put another value in), both only
--                   while the option stays on; "restored" (option turned 0, assistFrom put back),
--                   "off" (option is 0 and nothing the assist set is in the engine), "unavailable"
--                   (the engine value cannot be read or set, or the watch is disabled)
--   assistCount     the world saves the assist asked for this uptime (nil if none)
--   engineMinutes   the engine's SaveWorldEveryMinutes at the last reading or write (nil if unreadable)
local function worldStatus(now)
    local state, reason = worldGate(now)
    return {
        state = state, reason = reason, seq = world.trusted, saves = world.saves,
        sinceSaveMs = world.lastSaveAt and now - world.lastSaveAt or nil,
        expected = saveExpected(now),
        stallMaxMs = world.stallMax, stallAssist = world.stallAssist,
        assist = world.assist, assistFrom = world.assistFrom, assistMinutes = world.assistTo, assistCount = world.assistCount,
        engineMinutes = world.engine, lag = companionLags() or nil,
    }
end

-- What this process knows about the save, for the callers that must not guess and for the status
-- UI. `source` is "companion" once a marker was accepted during THIS uptime, and stays so: a
-- companion that stopped writing leaves its last marker "confirmed" here, and only `world` (state
-- "active", reason "companion_stale") says it fell behind the world saves. "none" means "no
-- watermark for this uptime" and never means "the companion is not running" - `status` is the one
-- that says which it was:
--   "idle"          - not polled yet this uptime
--   "missing"       - no such file (companion never wrote one, or not since this start)
--   "unreadable"    - the file is there but could not be opened or read
--   "malformed"     - not one small JSON object with the four fields in the right shapes
--   "foreign_realm" - another realm's marker
--   "other_epoch"   - a marker for an epoch other than the running one
--   "above_seq"     - claims a seq this process has not even issued yet
--   "regressed"     - below a seq already confirmed this uptime
--   "confirmed"     - accepted; `seq` is the watermark
-- `ageMs` is measured from the local time the last valid marker was accepted (not from the
-- marker's own clock) and is the age of that marker, not a claim that anything is online now.
function S.durableStatus()
    return {
        source = durableSeq ~= nil and "companion" or "none",
        seq = durableSeq,
        ageMs = durableAt ~= nil and (EC.now() - durableAt) or nil,
        status = durableState,
        world = worldStatus(EC.now()),
    }
end

-- What the epoch history says about a record stamped (epoch, seq). Four answers, and the fourth
-- is the one that keeps assets conserved: an epoch this bounded history no longer remembers is
-- neither durable nor rolled back, and a caller that cannot tell must hold the record instead of
-- guessing (ECRecovery).
--   "current"    - written by this process and not yet known to be in a save
--   "survived"   - it was inside the save its successor loaded, or (for the running epoch) inside
--                  the save the companion confirmed through S.pollDurable
--   "rolledback" - it was written above that save point and did not survive
--   "unknown"    - the epoch is no longer in the history, or the stamp is malformed
function S.epochVerdict(epoch, seq)
    if type(epoch) ~= "string" or epoch == "" or not finiteInt(seq) then return "unknown" end
    if epoch == md.meta.epoch then
        -- The history cannot judge the running epoch; a confirmed watermark can, for the part of
        -- it that is already in a save. Without one, every record of this epoch stays "current".
        if durableSeq ~= nil and seq <= durableSeq then return "survived" end
        return "current"
    end
    local n = seq
    for _, h in ipairs(md.meta.history) do
        if h.epoch == epoch then
            if n > (tonumber(h.loadedSeq) or 0) then return "rolledback" end
            return "survived"
        end
    end
    return "unknown"
end

-- True when a record stamped (epoch, seq) did not survive into the save its successor loaded.
-- A forgotten epoch answers false here, exactly as it always has; the callers that must tell
-- "not rolled back" from "cannot tell" read S.epochVerdict.
function S.isRolledBack(epoch, seq)
    if type(seq) ~= "number" then return false end
    return S.epochVerdict(epoch, seq) == "rolledback"
end

-- The same question about the claim behind a delivered object, which a save can carry for months:
-- an epoch the history has let go is still answered from md.meta.archive. Only the delivery stamps
-- read this (beginOut, the durable mark, the reconciliation page). Receipts, pending transfers and
-- the rollback ledger keep S.epochVerdict: what they retire, and when, is tied to that bounded
-- history (R.reclaimClosed, the ledger harvest), and an archived "rolledback" would pin them.
function S.claimVerdict(epoch, seq)
    local verdict = S.epochVerdict(epoch, seq)
    if verdict ~= "unknown" or type(epoch) ~= "string" or not finiteInt(seq) then return verdict end
    local loaded = type(md.meta.archive) == "table" and tonumber(md.meta.archive[epoch]) or nil
    if loaded == nil then return "unknown" end
    return seq > loaded and "rolledback" or "survived"
end

function S.modData()
    return md
end

function S.nextSeq()
    md.meta.seq = md.meta.seq + 1
    return md.meta.seq
end

-- Never let a recreated record reuse a seq from the rolled-back branch (rule four).
function S.bumpSeq(seq)
    if type(seq) == "number" and seq > md.meta.seq then
        md.meta.seq = seq
    end
end

function S.newId()
    return EC.makeId(md.meta.epoch, S.nextSeq())
end

-- ---------- command plumbing ----------

local handlers = {}
S.handlers = handlers

local function throttled(username, command, now)
    local perUser = lastCommandAt[username]
    if not perUser then
        perUser = {}
        lastCommandAt[username] = perUser
    end
    local last = perUser[command]
    -- either way round: a host clock put back would otherwise shut the command until it caught up
    if last and math.abs(now - last) < COMMAND_COOLDOWN_MS then
        return true
    end
    perUser[command] = now
    return false
end

-- Login handshake (stage A18 shape: the client sends it from its first OnTick, never from
-- OnGameStart). Everything the client needs to know about this server process goes here.
handlers.hello = function(player, args)
    local account = S.principal(player)
    reply(player, "hello.ack", {
        account = account,              -- whose money and mail this session is
        login = S.login(player),        -- the login name (character save) it came in with
        epoch = md.meta.epoch,
        shopThrough = S.Shop and S.Shop.pushedSeq,
        loadedSeq = md.meta.loadedSeq,
        schemaVersion = md.schemaVersion,
        version = EC.VERSION,
        remoteReadOnly = EC.sandbox("RemoteReadOnly", true),
        currencies = S.Config and S.Config.snapshot() or nil,
        options = S.Config and S.Config.options() or nil,
        optionsRev = S.Config and S.Config.optionsRev() or nil,
        -- The seasons a client needs before it can even label a board or a reward page. Taken
        -- through the same public projection the leaderboard replies use (ECStats.seasonState),
        -- so the handshake can never publish a season field the boards keep private.
        seasonState = S.Stats and S.Stats.seasonState() or nil,
        terminals = S.Terminal and S.Terminal.list() or nil,
        terminalRange = EC.TERMINAL_RANGE,
        atms = S.AtmMap and S.AtmMap.flat() or nil,   -- map ATMs seen so far, flat x, y, z (ECAtmMap)
        unclaimed = S.Mailbox and S.Mailbox.unclaimed(account) or 0,   -- the float button badge
        radio = S.Radio and S.Radio.clientInfo() or nil,   -- channel name registration on the client
        exchangeSources = S.Exchange and S.Exchange.sources() or nil,   -- deposit source id -> display name
    })
end

function S.refreshIdentity(player, account)
    if lastCommandAt[account] then lastCommandAt[account].hello = nil end
    reply(player, "identity.verified", {})
end

function S.dispatch(module, command, player, args)
    if module ~= EC.COMMAND_MODULE then return end
    if not S.nextWork() then S.tellOff(player); return end
    if not md then
        EC.log("command " .. tostring(command) .. " before ModData init, ignored")
        return
    end
    local handler = handlers[command]
    if not handler then
        EC.log("unknown command " .. tostring(command) .. " from " .. S.claimedName(player))
        return
    end
    local login = S.login(player)
    if not login then
        if S.Identity then S.Identity.refuse(player) end
        return
    end
    local username = S.accountOf(login)
    if throttled(login, command, EC.now()) then
        return
    end
    -- An old row brought back from a death is killed on sight (ECRecovery judgeReturn) and is no
    -- one's session: nothing acts for it.
    if S.isPhantom and S.isPhantom(player) then return end
    -- No command may act before this session's save has been matched against the world once
    -- (ECMailbox: a claim sent before hello would otherwise take a letter the save already has).
    if command ~= "hello" and S.ensureReconciled then S.ensureReconciled(player) end
    local ok, err = pcall(handler, player, args or {})
    if not ok then
        EC.log("command " .. tostring(command) .. " from " .. tostring(username) .. " failed: " .. tostring(err))
    end
end

-- ---------- lifecycle ----------

-- Modules register their ModData initializers here; they run in registration order right after
-- the root/meta block exists (both on start and when the harness simulates a restart).
local initializers = {}
function S.onInit(fn)
    initializers[#initializers + 1] = fn
end

-- What needs every module initialised, still before the first command, tick or heartbeat of this run.
local starters = {}
function S.onStarted(fn)
    starters[#starters + 1] = fn
end

function S.onServerStarted()
    if not S.initModData() then return end
    lastCommandAt = {}
    for _, fn in ipairs(initializers) do
        local ok, err = pcall(fn, md)
        if not ok then
            EC.log("module init failed: " .. tostring(err))
        end
    end
    for _, fn in ipairs(starters) do
        local ok, err = pcall(fn)
        if not ok then EC.log("module start failed: " .. tostring(err)) end
    end
    S.pollDurable(true)
    EC.log("server ready version=" .. EC.VERSION .. " schema=" .. tostring(md.schemaVersion)
        .. " epoch=" .. md.meta.epoch .. " loadedSeq=" .. tostring(md.meta.loadedSeq)
        .. " remoteReadOnly=" .. tostring(EC.sandbox("RemoteReadOnly", true)))
end

Events.OnServerStarted.Add(S.onServerStarted)
Events.OnClientCommand.Add(S.dispatch)

-- ---------- hand-edited files ----------

-- The host can edit catalog.json and the market whitelist.json. Each is read every
-- S.WATCH_MS; text that differs from the last text its module took in, and reads the same again
-- S.WATCH_SETTLE_MS later (so a file caught while it is being saved is normally not judged), is
-- handed to the module once. A missing file is left alone; one that exists but cannot be read is
-- too, and is logged once until it reads again; a refused text is not looked at again until it
-- changes. The engine gives Lua no modification time or size of a file (only cacheFileExists,
-- LuaManager), so the text itself is compared: one native string compare.
S.WATCH_MS = 30000
S.WATCH_SETTLE_MS = 2000
local watched, watchedAt, watchWait = {}, 0, 0

-- read() -> text or nil; seen() -> the last text the module loaded or refused; apply(text).
function S.watchFile(path, read, seen, apply)
    watched[#watched + 1] = { path = path, read = read, seen = seen, apply = apply }
end

function S.pollWatched()
    if md == nil then return end
    local now = EC.now()
    local since = now - watchedAt
    if since < 0 then
        -- the clock was set back: nothing seen before it counts as having waited
        for _, w in ipairs(watched) do w.pending = nil end
    elseif since < watchWait then
        return
    end
    watchedAt, watchWait = now, S.WATCH_MS
    for _, w in ipairs(watched) do
        local text = w.read()
        if text == nil then
            w.pending = nil
            local blind = EC.Storage.exists(w.path) == true
            if blind and not w.blind then
                EC.log(w.path .. " exists but cannot be read: hand edits wait until it can")
            end
            w.blind = blind
        else
            w.blind = false
            if text == w.seen() then
                w.pending = nil
            elseif text == w.pending then
                if not S.nextWork() then return end
                w.pending = nil
                local ok, err = pcall(w.apply, text)
                if not ok then EC.log("file reload failed: " .. tostring(err)) end
            else
                w.pending = text
                watchWait = S.WATCH_SETTLE_MS
            end
        end
    end
end

-- ---------- item metadata notices ----------

-- syncItemModData addresses an item in a carried bag by its holder's square
-- (ContainerID.setInventoryContainer), and a player has none until its first update after its
-- position arrives: a notice sent before that (the login reconcile) throws inside the engine,
-- which logs it and tells Lua nothing. An item straight in the main inventory needs no square
-- and goes at once; anything else waits until its holder has been seen on a square on two
-- earlier ticks. Two, because a new player joins the updated objects only after the frame its
-- position arrived in (GameServer.main), and a tick may come before that frame's update.
-- The only reference to syncItemModData (verify 12d).
S.ITEM_SYNC_WAIT_MS = 60000             -- a holder who never gets a square has left
local itemSyncs = {}                    -- { player, item | fn, at, seen }

local function sendItemSync(player, item)
    local ok, err = pcall(syncItemModData, player, item)
    if not ok then EC.log("item metadata notification failed: " .. tostring(err)) end
end

function S.syncItem(player, item)
    local ok, direct = pcall(function() return item:getContainer() == player:getInventory() end)
    if ok and direct then return sendItemSync(player, item) end
    -- the notice carries what the item holds when it goes: one waiting notice per item is enough
    for _, q in ipairs(itemSyncs) do if q.item == item and q.player == player then return end end
    itemSyncs[#itemSyncs + 1] = { player = player, item = item, at = EC.now(), seen = 0 }
end

-- Anything else that has to wait for the same moment (a removal done on a player's first tick is
-- announced once the client can be addressed): `fn` runs once, on the tick the holder is placed.
function S.afterPlaced(player, fn)
    itemSyncs[#itemSyncs + 1] = { player = player, fn = fn, at = EC.now(), seen = 0 }
end

function S.flushItemSyncs()
    if #itemSyncs == 0 then return end
    local now, waiting = EC.now(), {}
    for _, q in ipairs(itemSyncs) do
        local ok, placed = pcall(function() return q.player:getCurrentSquare() ~= nil end)
        placed = ok and placed
        if placed and q.seen >= 2 and q.fn then
            local done, err = pcall(q.fn)
            if not done then EC.log("deferred notification failed: " .. tostring(err)) end
        elseif placed and q.seen >= 2 then
            -- an item that left every container meanwhile has no address to send
            local held, there = pcall(function() return q.item:getContainer() ~= nil end)
            if held and there then sendItemSync(q.player, q.item) end
        elseif now - q.at < S.ITEM_SYNC_WAIT_MS then
            q.seen = placed and q.seen + 1 or 0
            waiting[#waiting + 1] = q
        else
            EC.log((q.fn and "deferred" or "item metadata") .. " notification given up: its holder had no square for " .. tostring(now - q.at) .. " ms")
        end
    end
    itemSyncs = waiting
end

-- What Economy still owes once it is off: the save interval it had set for itself goes back to what the server
-- had, once and only if nobody changed it since.
local function giveBackSaveInterval()
    if world.assist ~= "set" then return end
    world.assist = "restored"
    local ok, done = pcall(function()
        local opt = saveEveryOption()
        if opt:getValue() ~= world.assistTo then return false end
        opt:setValue(world.assistFrom)
        return true
    end)
    if ok and not done then return end
    EC.log("SaveWorldEveryMinutes " .. (ok and "set back" or "could not be set back") .. " from " .. tostring(world.assistTo)
        .. " to " .. tostring(world.assistFrom) .. ": Economy is off")
end

Events.OnTickEvenPaused.Add(function()
    if not md then return end
    if not S.nextWork() then
        if S.off then
            S.flushItemSyncs()                  -- changes already made that a client has not been told yet
            giveBackSaveInterval()
        end
        return
    end
    readDurable(false)
    S.pollWatched()
    S.flushItemSyncs()
    -- last: an error in the watch must not hold back the two above
    S.pollWorldSave()
end)

return S
