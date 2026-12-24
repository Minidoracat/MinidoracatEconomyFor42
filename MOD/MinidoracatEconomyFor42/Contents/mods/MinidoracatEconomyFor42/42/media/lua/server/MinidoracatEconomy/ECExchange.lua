-- MinidoracatEconomyFor42 - external deposits (Discord points and any other source the order
-- names), v1 inbound only (server authority; spec 12 stage H, persistence spec 5.4-5.5; the
-- third-party contract is docs/deposit-orders-api.md).
--
-- The companion is the single writer of MinidoracatEconomy/inbox/<orderId>.json
-- (a complete JSON object published by hard link). OnTickEvenPaused polls even on an empty
-- server. This module writes a listing probe, never the order files. Decisions are recorded
-- in ModData and reported as exchange.deposited / exchange.failed on the event stream.
--
-- Deciding an order: the tombstone (md.exchange.tombstones[orderId]) makes the file idempotent
-- while it is still on disk; the currency must be registered, exchangeable and enabled; the
-- pinned (rateVersion, rateSnapshot) must be the current rate or one of the last superseded
-- ones (Cfg.rateAccepted, no clock); amount must be what the pinned rate gives for the points
-- and lie in perOrderMin..perOrderMax; the per-account and server-wide daily caps count gross
-- deposits per reward day, every source together. Then a single posting from the source's
-- external account (EC.externalAccount: EXTERNAL_DISCORD_<currency> for an order that names no
-- source, EXTERNAL_<source>_<currency> otherwise) to the player (kind exchange_deposit,
-- requestId <source>:<orderId>): that account's balance is what the source has paid in. A
-- failure is final for that orderId (tombstone status "failed"); the caller refunds its points
-- once exchange.failed is durable.
--
-- Sources: md.exchange.sources[id] = display name, the one place the name lives (receipts and
-- ledger rows carry the id only, inside the account name and payload.sourceMod). An id is taken
-- on its first deposit, up to SOURCES_MAX; a later deposit that carries another name renames
-- it. Each change is an exchange.source event and a `config` push of the table.
--
-- Crash before the save: ModData rolls back (wallet and tombstone alike) but the inbox file is
-- still there, so the next poll replays it exactly once. Tombstones are dropped once their file
-- is gone (the companion only deletes after durability, so the tombstone itself is saved by
-- then); at TOMBSTONE_MAX new orders are refused (fail closed), nothing is evicted.
--
-- Directory listings can include old roots and omit unreadable entries. Gate the root first
-- and verify absence separately before releasing a tombstone.

if not MinidoracatEconomy or not MinidoracatEconomy.Auction then
    require "MinidoracatEconomy/ECAuction"
end
local EC = MinidoracatEconomy
local S = EC and EC.Server
local L = EC and EC.Ledger
local X = EC and EC.Export
local Cfg = EC and EC.Config
local R = EC and EC.Rewards
local W = EC and EC.Wallet
if not S or not S.AUTHORITY or not L or not X or not Cfg or not R or not W then
    return
end

EC.Exchange = EC.Exchange or {}
local Ex = EC.Exchange

Ex.DIR = X.ROOT .. "/inbox"
local PROBE = "ec-listing.txt"
local probePath = Ex.DIR .. "/" .. PROBE
Ex.POLL_MS = 2000
Ex.FILES_PER_POLL = 50
Ex.TOMBSTONE_MAX = 5000
Ex.PRUNE_EVERY_MS = 60000
Ex.ORDER_ID_MAX = 64
Ex.USERNAME_MAX = 64
Ex.DAILY_KEEP_DAYS = 31
Ex.SOURCE_ID_MAX = 16
Ex.SOURCE_NAME_MAX = 32      -- Kahlua # counts UTF-16 units, like the companion's JS length
Ex.SOURCES_MAX = 16

local md = nil
local lastPoll, lastPrune = 0, 0
local lastSeen = 0          -- .json files in the directory at the last poll (health)
local resumeAfter = ""

-- ---------- helpers ----------

local function isInt(v, lo, hi)
    return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

local function validOrderId(id)
    return type(id) == "string" and id ~= "" and #id <= Ex.ORDER_ID_MAX and string.match(id, "^[A-Za-z0-9_%-]+$") ~= nil
end

local function validSourceId(id)
    return type(id) == "string" and #id <= Ex.SOURCE_ID_MAX and string.match(id, "^[a-z][a-z0-9]*$") ~= nil
end

-- Data shown in every client's UI, held to the companion's rule (orders.ts SOURCE_NAME_BAD and
-- trim): no C0/C1 control character or line separator anywhere, no space of any kind at either
-- end. EC.unicodeChar spells a code point the way this runtime's strings hold it (UTF-16 units in
-- Kahlua, UTF-8 bytes offline), so the same names are refused in both.
local NAME_BAD, NAME_PAD = { EC.unicodeChar(0x2028), EC.unicodeChar(0x2029) }, {}
for c = 0x80, 0x9F do NAME_BAD[#NAME_BAD + 1] = EC.unicodeChar(c) end
for _, c in ipairs({ 0xA0, 0x1680, 0x202F, 0x205F, 0x3000, 0xFEFF }) do NAME_PAD[#NAME_PAD + 1] = EC.unicodeChar(c) end
for c = 0x2000, 0x200A do NAME_PAD[#NAME_PAD + 1] = EC.unicodeChar(c) end

local function validSourceName(name)
    if type(name) ~= "string" or name == "" or #name > Ex.SOURCE_NAME_MAX
        or string.find(name, "%c") or string.find(name, "^%s") or string.find(name, "%s$") then
        return false
    end
    for _, ch in ipairs(NAME_BAD) do
        if string.find(name, ch, 1, true) then return false end
    end
    for _, ch in ipairs(NAME_PAD) do
        if string.sub(name, 1, #ch) == ch or string.sub(name, -#ch) == ch then return false end
    end
    return true
end

-- A copy of the source table (hello.ack, config pushes, admin.system).
function Ex.sources()
    local out = {}
    for id, name in pairs(md.exchange.sources) do out[id] = name end
    return out
end

function Ex.sourceName(id)
    return md and type(id) == "string" and md.exchange.sources[id] or nil
end

-- Takes or renames a source after a deposit committed. Returns the name now on record.
local function noteSource(id, name)
    local before = md.exchange.sources[id]
    local after = name or before or id
    if after == before then return after end
    md.exchange.sources[id] = after
    X.emit("exchange.source", { source = id, name = after, before = before })
    S.broadcast("config", { exchangeSources = Ex.sources() })
    return after
end

local function readOrder(name)
    -- asked per file: a read falls back to the 42.22 tree, and its inbox may have appeared since the listing
    if not EC.Storage.here(Ex.DIR .. "/" .. name) then return nil, "not in the new folder" end
    local reader = nil
    local ok = pcall(function() reader = getFileReader(Ex.DIR .. "/" .. name, false) end)
    if not ok or not reader then return nil, "unreadable" end
    local text = nil
    pcall(function()
        local parts = {}
        for i = 1, 65 do
            local line = EC.Storage.line(reader:readLine())
            if line == nil then break end
            if i > 64 then return end
            parts[i] = line
        end
        text = table.concat(parts, "\n")
    end)
    pcall(function() reader:close() end)
    if type(text) ~= "string" or text == "" then return nil, "empty" end
    local doc, err = EC.jsonDecode(text)
    if type(doc) ~= "table" then return nil, "json: " .. tostring(err) end
    return doc
end

local function dailyRow(day, create)
    local t = md.exchange.daily[day]
    if not t then
        if not create then return nil end
        t = { total = {}, accounts = {} }
        md.exchange.daily[day] = t
        local oldest = R.dayKey(EC.now() - Ex.DAILY_KEEP_DAYS * 86400000)
        local stale = {}
        for k in pairs(md.exchange.daily) do if k < oldest then stale[#stale + 1] = k end end
        for _, k in ipairs(stale) do md.exchange.daily[k] = nil end
    end
    return t
end

local function tombstone(orderId, fields)
    fields.ts = EC.now()
    fields.seq = fields.seq or md.meta.seq
    fields.epoch = fields.epoch or md.meta.epoch
    md.exchange.tombstones[orderId] = fields
    md.exchange.count = md.exchange.count + 1
end

-- ---------- one order ----------

-- The payment an order id already got. Only two sources can have used an id: the default one, and
-- the one its prefix names.
local function paidAs(orderId)
    for _, source in ipairs({ EC.EXCHANGE_SOURCE_DEFAULT, string.match(orderId, "^([a-z][a-z0-9]*)%-") }) do
        local prior = L.priorResult(source .. ":" .. orderId)
        if prior and prior.ok then return prior, source end
    end
end

-- Returns "deposited" | "failed" | "skipped" | "deferred".
function Ex.process(order, orderId)
    if md.exchange.tombstones[orderId] then return "skipped" end
    if md.exchange.reused[orderId] then return "deferred", "order_reused" end
    local function fail(reason, extra)
        -- the source the order would have paid from, as on its deposited event: an order naming
        -- none is Discord's; a malformed one has none
        local src = nil
        if type(order) == "table" then
            if order.source == nil then src = EC.EXCHANGE_SOURCE_DEFAULT
            elseif validSourceId(order.source) then src = order.source end
        end
        local rec = { status = "failed", reason = reason, username = type(order) == "table" and order.username or nil,
            currency = type(order) == "table" and order.currency or nil, source = src }
        S.nextSeq()  -- The rejection itself must reach a save before the caller may refund.
        tombstone(orderId, rec)
        local ev = { orderId = orderId, reason = reason, username = rec.username, currency = rec.currency, source = rec.source,
            amount = type(order) == "table" and order.amount or nil, points = type(order) == "table" and order.points or nil }
        if type(extra) == "table" then for k, v in pairs(extra) do ev[k] = v end end
        X.emit("exchange.failed", ev)
        EC.log("deposit " .. orderId .. " failed: " .. reason)
        return "failed", reason
    end
    -- Stamped with the payment's own epoch and seq: given again later it is the same answer, and the
    -- companion does not take it for a second outcome.
    local function settled(txId, account, source)
        local epoch, seq = EC.parseId(txId)
        tombstone(orderId, { status = "deposited", txId = txId, username = order.username, account = account, currency = order.currency,
            amount = order.amount, source = source, epoch = epoch, seq = seq })
        X.emit("exchange.deposited", {
            orderId = orderId, username = order.username, account = account, currency = order.currency, points = order.points, amount = order.amount,
            rateSnapshot = order.rateSnapshot, rateVersion = order.rateVersion, txId = txId, creditSeq = seq, source = source,
            epoch = epoch, seq = seq,
        })
        return "deposited"
    end
    -- An id that was paid (its tombstone went with the file) comes before every check below: nothing
    -- in this file, and no rule that changed since, may refuse it, and neither the day's total nor
    -- the player hears of it twice.
    local prior, paidBy = paidAs(orderId)
    if prior then
        local same = prior.meta ~= nil and type(order) == "table" and order.orderId == orderId
            and (order.source == paidBy or order.source == nil and paidBy == EC.EXCHANGE_SOURCE_DEFAULT)
        for k, v in pairs(same and prior.meta or {}) do if k ~= "account" and order[k] ~= v then same = false end end
        if not same then
            -- Neither answer is safe: "deposited" would vouch for money nobody got, "failed" would
            -- have the caller refund an order that was paid. The file stays for a person to compare,
            -- and the id with the world: the ledger forgets old payments, this file must not outwait it.
            md.exchange.reused[orderId] = EC.now()
            EC.log("deposit " .. orderId .. " held: this id was paid as " .. prior.txId
                .. (prior.meta and " for a different order" or " before order contents were kept") .. "; compare them, then remove the inbox file")
            return "deferred", "order_reused"
        end
    end
    if md.exchange.count >= Ex.TOMBSTONE_MAX then
        -- fail closed without a tombstone: the file stays and is retried once room exists
        EC.log("deposit " .. orderId .. " deferred: tombstone cap")
        return "deferred", "tombstone_cap"
    end
    if prior then
        EC.log("deposit " .. orderId .. " [" .. paidBy .. "]: already credited as " .. prior.txId)
        return settled(prior.txId, prior.meta.account, paidBy)
    end
    if type(order) ~= "table" or order.orderId ~= orderId then return fail("invalid_order") end
    local source = order.source
    if source == nil then
        source = EC.EXCHANGE_SOURCE_DEFAULT
    elseif not validSourceId(source) then
        return fail("invalid_source", nil)
    end
    if order.sourceName ~= nil and not validSourceName(order.sourceName) then return fail("invalid_source", nil) end
    -- another source's ids carry its prefix, so two systems numbering orders alone never share a file
    if source ~= EC.EXCHANGE_SOURCE_DEFAULT and string.sub(orderId, 1, #source + 1) ~= source .. "-" then
        return fail("invalid_order", nil)
    end
    if md.exchange.sources[source] == nil and EC.countKeys(md.exchange.sources) >= Ex.SOURCES_MAX then
        return fail("source_limit", { max = Ex.SOURCES_MAX })
    end
    local username, currency = order.username, order.currency
    if type(username) ~= "string" or username == "" or #username > Ex.USERNAME_MAX or string.find(username, "%c") then return fail("invalid_order") end
    if type(currency) ~= "string" or not EC.CURRENCIES[currency] then return fail("unknown_currency") end
    if L.isSystemAccount(username) then return fail("invalid_order") end
    -- the order names a login; its caps, its money and its notice are that login's account
    local account = S.Identity.account(username)
    if not account then return "deferred", "not_ready" end
    local cur = Cfg.currency(currency)
    local ex = cur and cur.exchange
    if type(ex) ~= "table" then return fail("not_exchangeable") end
    if not cur.enabled then return fail("currency_disabled") end
    if not isInt(order.amount, 1, L.MAX_ABS_AMOUNT) or not isInt(order.points, 1, L.MAX_ABS_AMOUNT) then return fail("invalid_order") end
    if not isInt(order.rateVersion, 1, 1000000000) or not isInt(order.rateSnapshot, 1, L.MAX_ABS_AMOUNT) then return fail("invalid_order") end
    if not Cfg.rateAccepted(currency, order.rateVersion, order.rateSnapshot) then
        return fail("rate_mismatch", { currentVersion = ex.rateVersion, currentRate = ex.pointsPerCoin })
    end
    if order.amount ~= math.floor(order.points / order.rateSnapshot) then return fail("amount_mismatch") end
    if order.amount < ex.perOrderMin or order.amount > ex.perOrderMax then
        return fail("order_range", { min = ex.perOrderMin, max = ex.perOrderMax })
    end
    local ms = EC.now()
    local day = R.dayKey(ms)
    local row = dailyRow(day, false)
    local usedAccount = row and (row.accounts[account .. "\1" .. currency] or 0) or 0
    local usedServer = row and (row.total[currency] or 0) or 0
    if usedAccount + order.amount > ex.perAccountDaily then return fail("daily_cap", { scope = "account", cap = ex.perAccountDaily, used = usedAccount }) end
    if usedServer + order.amount > ex.serverDaily then return fail("daily_cap", { scope = "server", cap = ex.serverDaily, used = usedServer }) end
    local res = L.credit(account, currency, order.amount, EC.externalAccount(source, currency), {
        kind = "exchange_deposit", requestId = source .. ":" .. orderId, reasonCode = "exchange_deposit",
        -- what was paid for, to hold against an order that names this id again
        idemMeta = { username = username, account = account, currency = currency, amount = order.amount, points = order.points,
            rateSnapshot = order.rateSnapshot, rateVersion = order.rateVersion },
        payload = { orderId = orderId, points = order.points, rateSnapshot = order.rateSnapshot, rateVersion = order.rateVersion, sourceMod = source },
    })
    if res.error == "not_ready" then return "deferred", "not_ready" end     -- no answer about the order itself
    if not res.ok then return fail(res.error) end
    row = dailyRow(day, true)
    if type(row.total) ~= "table" then row.total = {} end
    row.total[currency] = (row.total[currency] or 0) + order.amount
    row.accounts[account .. "\1" .. currency] = usedAccount + order.amount
    settled(res.txId, account, source)
    local sourceName = noteSource(source, order.sourceName)
    EC.log("deposit " .. orderId .. " [" .. source .. "]: " .. account .. " +" .. tostring(order.amount) .. " " .. currency)
    -- the player hears about it when online; offline, the statement shows the receipt at the next login
    W.pushState(account)
    S.forAccount(account, function(p)
        S.reply(p, "exchange.notice", { orderId = orderId, currency = currency, amount = order.amount, points = order.points,
            source = source, sourceName = sourceName })
    end)
    return "deposited"
end

-- ---------- polling ----------

-- nil when the listing itself failed: that is not "no files", and a poll must not act on it
-- (the prune below would drop every tombstone and the next good listing would replay them all)
local function listInbox()
    local names, visible = {}, false
    local ok, list = pcall(listFilesInZomboidLuaDirectory, Ex.DIR)
    if not ok or not list then return nil end
    local mixed = EC.Storage.mixed(Ex.DIR)
    local walked = pcall(function()
        for i = 0, list:size() - 1 do
            local name = tostring(list:get(i))
            if name == PROBE then visible = true
            elseif string.match(name, "^[A-Za-z0-9_%-]+%.json$") and (not mixed or EC.Storage.here(Ex.DIR .. "/" .. name)) then
                names[#names + 1] = name
            end
        end
    end)
    if not walked then return nil end
    return names, visible
end

-- Nothing left for a poll to do with its file.
local function decided(orderId)
    return md.exchange.tombstones[orderId] ~= nil or md.exchange.reused[orderId] ~= nil
end

function Ex.poll()
    local names, visible = listInbox()
    if names == nil then
        EC.log("inbox listing failed; skipping this poll")
        return
    end
    lastSeen = #names
    -- Reserve the first slot for the next pending name regardless of listing order or removals.
    -- The rest use directory order, so a large inbox needs no full sort.
    local present, first, after = {}, nil, nil
    for i, name in ipairs(names) do
        local orderId = string.sub(name, 1, #name - 5)
        present[orderId] = true
        if not decided(orderId) then
            if not first or name < names[first] then first = i end
            if name > resumeAfter and (not after or name < names[after]) then after = i end
        end
    end
    local start, processed = after or first, 0
    resumeAfter = start and names[start] or ""
    for offset = 0, #names - 1 do
        if not start or processed >= Ex.FILES_PER_POLL then break end
        local name = names[(start + offset - 1) % #names + 1]
        local orderId = string.sub(name, 1, #name - 5)
        if not decided(orderId) then
            if not S.nextWork() then return end     -- the rest of the orders wait for the next start
            processed = processed + 1
            local order, err = readOrder(name)
            if order == nil then
                -- Leave unreadable orders undecided so a verified repair can be picked up.
                EC.log("inbox " .. name .. " unreadable: " .. tostring(err))
            else
                Ex.process(order, orderId)
            end
        end
    end
    local now = EC.now()
    if now - lastPrune >= Ex.PRUNE_EVERY_MS then
        lastPrune = now
        if not S.nextWork() then return end
        -- A denied directory can look like a successful empty listing AND a missing file.
        if not visible or EC.Storage.exists(probePath) ~= true then
            EC.log("cannot verify inbox listing; retaining deposit outcomes")
            return
        end
        -- The companion persists the verified terminal outcome before removing an order.
        for _, map in ipairs({ md.exchange.tombstones, md.exchange.reused }) do
            local gone = {}
            for orderId in pairs(map) do
                if not present[orderId] and EC.Storage.exists(Ex.DIR .. "/" .. orderId .. ".json") == false then gone[#gone + 1] = orderId end
            end
            for _, orderId in ipairs(gone) do map[orderId] = nil end
            if map == md.exchange.tombstones then md.exchange.count = md.exchange.count - #gone end
        end
    end
end

function Ex.onTick()
    if not md then return end
    local now = EC.now()
    if now - lastPoll < Ex.POLL_MS then return end
    lastPoll = now
    Ex.poll()
end

-- Admin / health view. `sources`: per source, what it has paid in so far per currency (the
-- negated balance of its external account; an admin's reversal books against SYSTEM_ADJUST).
function Ex.stats()
    local n = EC.countKeys(md.exchange.tombstones)
    local today = dailyRow(R.dayKey(EC.now()), false)
    local total = {}
    if today and type(today.total) == "table" then for k, v in pairs(today.total) do total[k] = v end end
    local sources = {}
    for id, name in pairs(md.exchange.sources) do
        local paid = {}
        for _, currency in ipairs(EC.CURRENCY_ORDER) do
            local value = -L.getBalance(EC.externalAccount(id, currency), currency).available
            if value ~= 0 then paid[currency] = value end
        end
        sources[#sources + 1] = { id = id, name = name, paid = paid }
    end
    EC.sortSafe(sources, function(a, b) return a.id < b.id end)
    return { tombstones = n, tombstoneMax = Ex.TOMBSTONE_MAX, inboxFiles = lastSeen, lastPollAt = lastPoll, depositedToday = total, sources = sources }
end

-- Recorded outcome of one order (nil when unknown here: never seen, or already pruned).
function Ex.order(orderId)
    if not validOrderId(orderId) then return nil end
    return md.exchange.tombstones[orderId]
end

function Ex.init(root)
    md = root
    md.exchange = md.exchange or { tombstones = {}, count = 0, daily = {} }
    if type(md.exchange.daily) ~= "table" then md.exchange.daily = {} end
    -- Discord was the only source before sources existed; its name is known before its next order
    if type(md.exchange.sources) ~= "table" then md.exchange.sources = {} end
    -- orderId -> ms: paid once, and a file asked for something else under the same id (Ex.process)
    if type(md.exchange.reused) ~= "table" then md.exchange.reused = {} end
    for orderId in pairs(md.exchange.reused) do EC.log("deposit " .. orderId .. " is still held: compare it with its payment, then remove the inbox file") end
    if md.exchange.sources[EC.EXCHANGE_SOURCE_DEFAULT] == nil then md.exchange.sources[EC.EXCHANGE_SOURCE_DEFAULT] = "Discord" end
    local n = EC.countKeys(md.exchange.tombstones)
    md.exchange.count = n
    lastPoll, lastPrune, resumeAfter = 0, 0, ""
    if EC.Storage.exists(probePath) == false and not EC.Storage.write(probePath, { "MinidoracatEconomy" }) then
        EC.log("cannot create inbox listing probe; check inbox permissions")
    end
    Cfg.emitExchangeConfig()
    EC.log("exchange: " .. tostring(n) .. " tombstones")
end

S.Exchange = Ex
S.onInit(Ex.init)
S.addTick(Ex.onTick)
return Ex
