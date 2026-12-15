-- MinidoracatEconomyFor42 - generic entitlements (API rev 2, server authority).
--
-- A source (ECIntegration) registers products (ECEntitlementPlans owns their price sheets);
-- players buy permanent units and any number of independent rentals (each with its own units,
-- period, renewal and auto-renew consent), and admins refund a paid order. Consumers read
-- `entitlement.usable` and nothing else (contract supplement 1).
--
-- Global ModData (public, financial only - never vehicle ids, coordinates or ACLs):
--   md.entitlements.rows[modId][username][productId] = Row
--   Row = { rev,                         -- CAS token, only grows; rows are never deleted
--           perm,                        -- committed permanent units (durable or not)
--           pp    = { q, o, epoch, seq, ts, tx } | nil,   -- the part of perm not proven saved
--           rentals = { Rental, ... },   -- creation order, <= RENTALS_MAX; an ended one is pruned
--           orders = { { id, kind, q, amt, cur, tr, rental?, periods?, auto?, renewal?, st, epoch, seq, ts, tx,
--                        activatedAt?, prev?, rf? }, ... newest first, <= ORDERS_KEEP },
--           notice = { code, at, error?, rental? } | nil,
--           ends = { { rental, code, at, paidUntil, graceUntil, nameKey }, ... } | nil }   -- "ended"
--                  owed to the owner of rentals the plan lapsed, which left the row already
--   Rental = { id,                       -- the order id that created it
--              q,                        -- its units, fixed for its whole life
--              lease = { price, D, G, R, cur, amt, tr, k?, start, paidUntil, cycle, last, phase?, reminded?, told?, hush?, lapsed? } | nil,
--                (lapsed: the error code of a plan lapse at the end of this period; a rental ending
--                with it leaves an ended notice in row.ends. told: the paused-terms stage its owner
--                heard; 0 on an auto-renewal of a period whose owner never heard resumed, owed on login.
--                hush: the owner paid this period by hand after hearing the pause: no login repeats)
--              pend  = { o, q, price, D, G, R, cur, amt, tr, k?, renewal?, auto?, epoch, seq, ts, tx } | nil,
--              auto  = { on, gen, price?, cur?, D?, tr, rev, why?, epoch, seq, at } | nil }
--   D/G/R are milliseconds (period, grace, reminder); price is the rent per unit; tr is the plan
--   revision the terms came from. A player's order may pay k consecutive periods at once (API rev 7,
--   quote `periods`): D stays one period, amt is the whole order, k (periods? on the order) is kept
--   only when above 1. Auto-renew always pays one period.
--   A rental is a contract: each period records the terms it was paid under, and an auto-renew
--   consent records the money terms the player agreed to (unit price, currency, period). Renewals run
--   only while the plan still offers exactly those with rentals and auto-renew on (planAllows); other
--   plan edits (purchase fields, grace, reminder) leave the consent alone, and a lower rentalLimit
--   waits like missing money (limit_reached).
--   Rentals are independent of each other; usable is perm + the units of every live rental, and all
--   rentals together stay within plan.rentalLimit.
--
-- Money and entitlement switch together (contract FINAL 1): every check - including the
-- consumer's validatePurchase, called before the row and the quote are read again for the CAS -
-- runs first, then the new rows are built copy-on-write and handed to L.post as a data-only
-- commit descriptor. L.post stamps them and publishes them with rawset after validation and
-- before any wallet moves; listeners and our own notifications run only after both are complete.
--
-- Durability (FINAL 2): only pending children carry stamps (pp, pend, auto, orders, refunds).
-- A stamp is proven saved when it came with the save this process loaded (another epoch, seq <=
-- loadedSeq) or when the companion confirmed this epoch's save up to it. Nothing else counts -
-- not the bounded epoch history, not a clock. Confirmed permanent units and a lease body carry no
-- stamp, so twenty restarts cannot age them away. Unproven payments are pending and never usable.
--
-- Rental activation (FINAL 3-5): once the payment is proven saved, an `act` line naming the order
-- and the activation time is appended to the journal and read back; only then does the period
-- start at that time. A crash before the next world save replays the same time, so any number of
-- crashes gives the same paidUntil. A cancelled or lapsed auto-renew stops at once and appends an
-- `off` line bound to its consent generation, replayed on start against the same generation only;
-- the cancel counts as done only once that line is read back (or the off state is proven saved),
-- and a line that could not be written is owed and written again once it can. A journal that cannot
-- be read, is malformed or full pauses activation and renewals (paused_system) - it never falls
-- back to "now" - while every confirmed entitlement stays usable. The file is only ever emptied as
-- a whole, when no line is needed any more.
--
-- Instant products (registerProduct{ instant = true }) skip that wait: the payment takes effect in
-- its own commit - permanent units straight into perm (no pp), a rental period from the payment time
-- (a renewal continues from paidUntil, past grace from the payment time, like activate) with no `act`
-- line - and an auto-renew consent counts at once, so the scheduler charges it unsaved. Money,
-- units and consent all sit in the same ModData, so a crash rolls them back together. Only a cancel
-- still writes its `off` line (a crash must not bring a cancelled consent back). Their orders, refunds
-- and consents never make the snapshot pending; pp / pend an older save left still settle as above.
--
-- Scheduler: OnTickEvenPaused (fires on an empty dedicated server, AGENTS.md API table), one step
-- per STEP_MS, at most ROWS_PER_STEP rows with rentals per step. Expiry and grace are computed from the clock
-- on every read; the scheduler only sends notices, activates, and charges consented renewals: the
-- first attempt at paidUntil, insufficient funds retried every hour until grace ends (then the
-- consent lapses), other errors paused and retried without touching the consent. A server that was
-- down for several periods charges one period and starts it at activation - no arrears. A consent
-- the plan stopped charging is told to its owner stage by stage (tellPaused, lease.told) and lapses
-- when grace ends (lapsed_terms); that rental leaves like any other and its "ended" waits in row.ends.
--
-- Frozen products (registerProduct{ freezeWhenAbsent = true }, API rev 4): the flag is kept on the
-- plan row. A flagged product that is not registered in this process stands still - no expiry, no
-- grace, no reminder, no renewal charge, no activation - from start until it registers again; one
-- still missing when FREEZE_WINDOW_MS after start have passed gets frozenAt = the start time and its
-- rentals read `frozen`. Registering it again moves every lease of the product (and the earlier
-- periods a refund would go back to) by the time it stood still, so each rental keeps the time it
-- had left; consents stay as they were. frozenAt sits in Global ModData: a crash before the save
-- loses at most the frozen time since that save.

if not MinidoracatEconomy or not MinidoracatEconomy.Admin then
    require "MinidoracatEconomy/ECAdmin"
end
if not MinidoracatEconomy or not MinidoracatEconomy.EntitlementPlans then
    require "MinidoracatEconomy/ECEntitlementPlans"
end
local EC = MinidoracatEconomy
local S = EC and EC.Server
local L = EC and EC.Ledger
local X = EC and EC.Export
local G = EC and EC.Integration
local A = EC and EC.Admin
local P = EC and EC.EntitlementPlans
if not S or not S.AUTHORITY or not L or not X or not G or not A or not P then
    return
end

EC.Entitlements = EC.Entitlements or {}
local E = EC.Entitlements

E.QUOTE_TTL_MS = 120000
E.PERMANENT_QTY_MAX = 100
-- the most periods one rental order may pay at once (quote `periods`)
E.RENTAL_PERIODS_MAX = 365
E.ORDERS_KEEP = 20
-- ponytail: the admin order list sorts every row's ring on each page (rows x ORDERS_KEEP orders);
-- index orders by time if a server grows to many thousands of paying accounts.
E.ORDERS_PAGE = 50
-- ponytail: entitlement.list answers at most this many products in one reply (an envelope with a
-- full order ring, RENTALS_MAX rentals and every key at its longest is about 14 KB by S.wireBytes,
-- so 30 stay under half of S.REPLY_MAX_BYTES); page the list if one login ever holds more products.
E.LIST_MAX = 30
-- ponytail: a fixed cap on rentals per account keeps the row and the player's list small; raise it
-- (and page the list) if hosts want many small rentals.
E.RENTALS_MAX = 10
E.STEP_MS = 1000
E.ROWS_PER_STEP = 20
E.FUNDS_RETRY_MS = 3600000
E.SYSTEM_RETRY_MS = 600000
E.CONSENT_COOLDOWN_MS = 60000
E.JOURNAL_FILE = "MinidoracatEconomy/entitlements-journal.json"
E.JOURNAL_MAX_LINES = 10000
E.JOURNAL_RETRY_MS = 60000
E.HOUR_MS = 3600000
E.DAY_MS = 86400000
-- ponytail: a fixed ring of quotes closed unpaid, the only "not paid" proof getOrder has for this
-- epoch; past it an old quote reads unknown. Grow it if clients look orders up much later.
E.CLOSED_KEEP = 256
-- ponytail: a fixed wait for late registrations before an absent product counts as frozen; one that
-- registers inside it is never frozen, and the wait counts against its leases like any other time.
E.FREEZE_WINDOW_MS = 60000
E.ENDED_KEEP_MS = 30 * 86400000   -- an "ended" notice an owner never logged in for is dropped after this

local root, ent = nil, nil          -- ModData root, root.entitlements
local quotes = {}                    -- orderId -> live quote (RAM, this process only)
local quoteOf = {}                   -- rowKey -> orderId of the one live quote
local closed, closedRing, closedAt = {}, {}, 0   -- orderId -> { key, error? } of a quote closed unpaid (ring)
local offOwed = {}                   -- rentalKey -> true: a consent switched off here, its `off` line not read back yet
local waiting = {}                   -- rowKey -> ref: rows with something not yet proven saved
local leaseRefs, leaseSet, cursor = {}, {}, 1
local nextRetry = {}                 -- rentalKey -> ms before which auto-renew does not try again
local cooldown = {}                  -- rentalKey -> ms before which a new consent is refused
local toldTo = {}                    -- rentalKey -> the player object last told a paused stage (tellPaused)
local listeners = {}                 -- modId -> { fn, ... }
local journal = { state = "ok", lines = 0, needSeq = 0, readAt = 0 }
local lastStep, lastW, dirty = 0, nil, false
local startedAt, windowOpen = 0, true   -- E.init time; registrations are still awaited

-- A product that asked to stand still while absent and is not registered in this process: nothing
-- runs for its rentals (before the window closes as well, so a late registration finds them as is).
local function standsStill(modId, productId)
    local pr = P.row(modId, productId)
    return pr ~= nil and pr.freeze == true and P.product(modId, productId) == nil
end

-- ---------- small helpers ----------

local function isInt(v)
    return type(v) == "number" and v == math.floor(v) and v > -1e15 and v < 1e15
end

local function validMod(m)
    return type(m) == "string" and #m <= G.MOD_ID_MAX and string.match(m, "^[A-Za-z0-9_%-]+$") ~= nil
end

local function validProduct(p)
    return type(p) == "string" and #p <= P.PRODUCT_ID_MAX and string.match(p, "^[a-z0-9_]+$") ~= nil
end

local function validUser(u)
    return type(u) == "string" and u ~= "" and #u <= 64 and not string.find(u, "%c") and not L.isSystemAccount(u)
end

local function validId(o)
    return type(o) == "string" and o ~= "" and #o <= G.REQUEST_ID_MAX and not string.find(o, "%c")
end

local function fail(code)
    return { ok = false, error = code }
end

local function rowKey(m, u, p)
    return m .. "\1" .. u .. "\1" .. p
end

local function rowOf(m, u, p)
    local byUser = ent and ent.rows[m]
    local byProduct = byUser and byUser[u]
    return byProduct and byProduct[p] or nil
end

local function rowsOf(m)
    local byUser = ent.rows[m]
    if not byUser then
        byUser = {}
        ent.rows[m] = byUser
    end
    return byUser
end

local function copyTable(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end

-- One rental of a row by id (and its index), or nil.
local function rentalOf(row, id)
    for i, r in ipairs(row and row.rentals or {}) do
        if r.id == id then return r, i end
    end
    return nil
end

-- Process state that belongs to one rental (retry clock, consent cooldown, owed off line).
local function rentalKey(ref, id)
    return rowKey(ref.m, ref.u, ref.p) .. "\1" .. tostring(id)
end

-- The copy-on-write start of every financial change: a new row table (rev + 1) with new orders and
-- rentals arrays; nested tables (a rental included) are replaced, never edited.
local function nextRowOf(row)
    local out = row and copyTable(row) or {}
    out.rev = (out.rev or 0) + 1
    out.perm = out.perm or 0
    local orders, rentals = {}, {}
    for i, o in ipairs(row and row.orders or {}) do orders[i] = o end
    for i, r in ipairs(row and row.rentals or {}) do rentals[i] = r end
    out.orders, out.rentals = orders, rentals
    return out
end

local function trackLease(ref)
    local k = rowKey(ref.m, ref.u, ref.p)
    if leaseSet[k] then return end
    leaseSet[k] = true
    leaseRefs[#leaseRefs + 1] = ref
end

local function wait(ref)
    waiting[rowKey(ref.m, ref.u, ref.p)] = ref
end

-- ---------- durability ----------

-- "confirmed" when the stamp came with the save this process loaded or is inside this epoch's
-- companion watermark `w`; "pending" for this epoch above it; "unknown" for anything else.
local function verdict(stamp, w)
    if type(stamp) ~= "table" then return "unknown" end
    local e, s = stamp.epoch, stamp.seq
    if type(e) ~= "string" or not isInt(s) then return "unknown" end
    if e ~= root.meta.epoch then
        if s <= root.meta.loadedSeq then return "confirmed" end
        return "unknown"
    end
    if w ~= nil and s <= w then return "confirmed" end
    return "pending"
end

local function pendingPermanent(row, w)
    if row.pp and verdict(row.pp, w) ~= "confirmed" then return row.pp.q end
    return 0
end

local function leaseLive(lease, now)
    return lease ~= nil and now < lease.paidUntil + lease.G
end

-- Rented units that count against plan.rentalLimit: every rental live now or with a payment on the
-- way (`except` leaves one rental out, for its own renewal).
local function committed(row, now, except)
    local n = 0
    for _, r in ipairs(row and row.rentals or {}) do
        if r ~= except and (r.pend ~= nil or leaseLive(r.lease, now)) then n = n + r.q end
    end
    return n
end

-- Rented units usable now.
local function rentedLive(row, now)
    local n = 0
    for _, r in ipairs(row and row.rentals or {}) do
        if leaseLive(r.lease, now) then n = n + r.q end
    end
    return n
end

-- The money terms a consent was given for, against the plan as it stands: auto-renew charges only
-- while they are the same. A changed price, currency or period waits for the player's new consent.
-- (A plan row an older version saved may lack a field: it simply does not match.)
local function sameTerms(auto, plan)
    return auto.price == plan.rentalPrice and auto.cur == plan.rentalCurrency and auto.D == (plan.rentalDays or 0) * E.DAY_MS
end

-- Whether the plan as it stands would charge this consent: the one definition the snapshot, the
-- scheduler, the player's notices and the admin's counts share.
local function planAllows(auto, plan)
    return sameTerms(auto, plan) and plan.rentalEnabled == true and plan.autoRenewAllowed == true
end

-- `instant`: the product's orders, refunds and consents take effect when committed; only pp / pend
-- an older save left can still be pending.
local function hasPending(row, w, instant)
    if pendingPermanent(row, w) > 0 then return true end
    for _, r in ipairs(row.rentals or {}) do
        if r.pend or (not instant and r.auto and verdict(r.auto, w) ~= "confirmed") then return true end
    end
    if instant then return false end
    for _, o in ipairs(row.orders or {}) do
        if verdict(o, w) ~= "confirmed" then return true end
        if o.rf and verdict(o.rf, w) ~= "confirmed" then return true end
    end
    return false
end

-- Read each time: the save assist (ECServer) may set the engine value while the server runs.
local function serverSaveMinutes()
    local ok, v = pcall(function() return getServerOptions():getInteger("SaveWorldEveryMinutes") end)
    return ok and type(v) == "number" and v or nil
end

-- Why something is still pending, for the player (oracle section 4).
local function waitInfo(ds)
    if journal.state ~= "ok" then return { code = "journal_blocked", journal = journal.state } end
    local code = "await_restart"
    if ds.status == "confirmed" then
        code = "await_save"
    elseif ds.status == "idle" or ds.status == "other_epoch" then
        code = "await_first_save"
    end
    return { code = code, saveMinutes = serverSaveMinutes(), confirmedAgoMs = ds.ageMs }
end

-- ---------- journal ----------

-- All lines, or nil + "unreadable" | "full". A missing file is an empty journal; a file that
-- exists but cannot be opened is not (getFileReader returns nil for both, LuaManager.java:5949-5960).
local function readJournal()
    if not EC.Storage.clear(E.JOURNAL_FILE) then return nil, "unreadable" end
    local reader = nil
    local ok = pcall(function() reader = getFileReader(E.JOURNAL_FILE, false) end)
    if not ok or not reader then
        local checked, exists = pcall(cacheFileExists, E.JOURNAL_FILE)
        if ok and checked and exists == false then return {} end
        return nil, "unreadable"
    end
    local lines, over = {}, false
    local readOk = pcall(function()
        for _ = 1, E.JOURNAL_MAX_LINES + 1 do
            local line = EC.Storage.line(reader:readLine())
            if line == nil then return end
            lines[#lines + 1] = line
        end
        over = true
    end)
    pcall(function() reader:close() end)
    if not readOk then return nil, "unreadable" end
    if over then return nil, "full" end
    return lines
end

local function parseLine(text)
    local rec = EC.jsonDecode(text)
    if type(rec) ~= "table" or type(rec.realm) ~= "string" or type(rec.src) ~= "string"
        or type(rec.acct) ~= "string" or type(rec.prod) ~= "string" then
        return nil
    end
    if rec.k == "act" then
        if type(rec.o) ~= "string" or not isInt(rec.at) then return nil end
    elseif rec.k == "off" then
        if not isInt(rec.gen) then return nil end
    else
        return nil
    end
    return rec
end

-- getFileWriter reports no I/O error (family pitfalls), so a line counts only once it is read back.
-- A failure pauses activation and renewals; the file is read again after JOURNAL_RETRY_MS.
local function appendJournal(rec)
    if journal.state ~= "ok" then return false end
    local why = "full"
    if journal.lines < E.JOURNAL_MAX_LINES then
        local text = EC.jsonEncode(rec)
        if EC.Storage.commit(E.JOURNAL_FILE, { text }, E.JOURNAL_MAX_LINES, true, journal.rows) then
            journal.lines = journal.lines + 1
            journal.rows[journal.lines] = text
            return true
        end
        why = "write_failed"
    end
    journal.state, journal.readAt = why, EC.now()
    EC.log("entitlement journal append failed (" .. tostring(why) .. "); activation and renewals paused")
    return false
end

-- Empty the whole file (never a partial rewrite) once no line in it is needed. Only an empty
-- read-back counts: a writer that does not open (or a file that stays) keeps every line and pauses
-- like a failed append, tried again after JOURNAL_RETRY_MS.
local function truncateJournal()
    local lines, why = readJournal()
    local same = lines and #lines == journal.lines
    if same then
        for i, line in ipairs(lines) do
            if line ~= journal.rows[i] then same = false break end
        end
    end
    if same and EC.Storage.write(E.JOURNAL_FILE, {}) then
        journal.lines, journal.rows, journal.needSeq = 0, {}, 0
        return
    end
    journal.state, journal.readAt = why or "write_failed", EC.now()
    EC.log("entitlement journal clear unconfirmed; activation and renewals paused")
end

-- ---------- activation ----------

-- The period(s) payment `pend` buys for a rental whose lease is `lease`, starting at `at`: a lease
-- still live (or in grace) continues from its paidUntil, anything else starts at `at`.
local function nextLeaseOf(pend, lease, at)
    local continuing = lease ~= nil and at < lease.paidUntil + lease.G
    return {
        price = pend.price, D = pend.D, G = pend.G, R = pend.R, cur = pend.cur, amt = pend.amt, tr = pend.tr,
        k = pend.k, start = continuing and lease.start or at,
        paidUntil = (continuing and lease.paidUntil or at) + pend.D * (pend.k or 1),
        cycle = (lease and lease.cycle or 0) + 1, last = pend.o, phase = "active",
        -- an auto-renewal whose owner heard paused / due but never resumed still owes resumed
        told = (pend.auto and lease and lease.told) and 0 or nil,
        -- paid by hand after hearing the pause: the owner acted on it (user 2026-11-16)
        hush = (not pend.auto and lease and (lease.told or 0) > 0) or nil,
    }, continuing
end

-- Start (or continue) the paid period of rental `r`'s pending payment at `at`. Only called with the
-- payment proven saved and `at` already in the journal (or read from it).
local function activate(ref, row, r, at)
    local pend, lease = r.pend, r.lease
    local nextLease, continuing = nextLeaseOf(pend, lease, at)
    local orders = {}
    for i, o in ipairs(row.orders) do
        if o.id == pend.o then
            local c = copyTable(o)
            c.prev, c.activatedAt = lease, at
            orders[i] = c
        else
            orders[i] = o
        end
    end
    local seq = S.nextSeq()
    row.orders, r.lease, r.pend = orders, nextLease, nil
    row.rev = row.rev + 1
    row.notice = { code = continuing and "renewed" or "activated", at = at, rental = r.id }
    if seq > journal.needSeq then journal.needSeq = seq end
    trackLease(ref)
    X.emit("entitlement.activated", { sourceMod = ref.m, username = ref.u, productId = ref.p, orderId = pend.o,
        rental = r.id, at = at, paidUntil = nextLease.paidUntil, continuing = continuing })
end

local function startPeriod(ref, row, r, now)
    if journal.state ~= "ok" then return false end
    local ok = appendJournal({ k = "act", realm = root.meta.realmId, src = ref.m, acct = ref.u, prod = ref.p,
        o = r.pend.o, at = now })
    if not ok then
        row.notice = { code = "activation_blocked", at = now, rental = r.id }
        return false
    end
    activate(ref, row, r, now)
    return true
end

-- Switch rental `r`'s consent off: at once in this process (the scheduler stops charging it), then
-- an `off` line bound to that rental and generation, appended and read back. True once that line is
-- in the journal or the off state is proven saved. Until then a crash before the next world save
-- brings the saved consent back, so no caller may report the switch as done: the line stays owed and
-- is tried again by the next call (a resent cancel, settleWaiting once the journal works again).
-- `journaled`: the line was just read from the journal (replay), there is nothing to append.
local function consentOff(ref, row, r, why, now, journaled)
    local k = rentalKey(ref, r.id)
    local auto = r.auto
    nextRetry[k], toldTo[k] = nil, nil
    if auto and auto.on then
        local seq = S.nextSeq()
        row.rev = row.rev + 1
        r.auto = { on = false, gen = auto.gen, tr = auto.tr, rev = row.rev, why = why,
            epoch = root.meta.epoch, seq = seq, at = now }
        -- a line that landed but could not be read back is still needed until this state is saved
        if seq > journal.needSeq then journal.needSeq = seq end
        offOwed[k] = true
        wait(ref)
    end
    if offOwed[k] == nil then return true end
    -- the line keeps a plan lapse and its cause (endedNotice needs them after a crash); older
    -- readers ignore the extra field
    local lapsed = r.auto.why == "lapsed_terms" and r.lease and r.lease.lapsed or nil
    if journaled or verdict(r.auto, S.durableStatus().seq) == "confirmed" or appendJournal({ k = "off",
        realm = root.meta.realmId, src = ref.m, acct = ref.u, prod = ref.p, rental = r.id, gen = r.auto.gen,
        lapsed = lapsed, at = now }) then
        offOwed[k] = nil
        return true
    end
    return false
end

-- Read the journal and replay what the loaded rows still need (start, and every retry while it
-- is broken). Lines only ever match their own pending order / rental consent generation; an `off`
-- line without a rental (written before rentals existed) matches nothing.
local function loadJournal(now)
    journal.readAt = now
    local lines, why = readJournal()
    if lines == nil then
        journal.state = why
        return false
    end
    local realm = root.meta.realmId
    local acts, offs = {}, {}
    for _, text in ipairs(lines) do
        if text ~= "" then
            local rec = parseLine(text)
            if rec == nil then
                journal.state = "malformed"
                EC.log("entitlement journal has a malformed line; activation and renewals paused, file kept")
                return false
            end
            local row = rec.realm == realm and rowOf(rec.src, rec.acct, rec.prod) or nil
            if row and rec.k == "act" then
                for _, r in ipairs(row.rentals or {}) do
                    if r.pend and r.pend.o == rec.o then acts[#acts + 1] = rec end
                end
            elseif row and rec.k == "off" then
                local r = rentalOf(row, rec.rental)
                if r and r.auto and r.auto.gen == rec.gen
                    and (r.auto.on or offOwed[rentalKey({ m = rec.src, u = rec.acct, p = rec.prod }, r.id)]) then
                    offs[#offs + 1] = rec    -- a consent to replay, or an owed line that landed after all
                end
            end
        end
    end
    journal.state, journal.lines, journal.rows = "ok", #lines, lines
    local lapses = {}
    for _, rec in ipairs(offs) do
        local row = rowOf(rec.src, rec.acct, rec.prod)
        local why = "cancel_replayed"
        if type(rec.lapsed) == "string" then
            why = "lapsed_terms"
            lapses[#lapses + 1] = rec
        end
        consentOff({ m = rec.src, u = rec.acct, p = rec.prod }, row, rentalOf(row, rec.rental), why, now, true)
    end
    for _, rec in ipairs(acts) do
        local ref = { m = rec.src, u = rec.acct, p = rec.prod }
        local row = rowOf(rec.src, rec.acct, rec.prod)
        for _, r in ipairs(row.rentals) do
            if r.pend and r.pend.o == rec.o then activate(ref, row, r, rec.at) end
        end
    end
    -- a lapse marks the period it ended, which a replayed activation may only now have rebuilt
    for _, rec in ipairs(lapses) do
        local r = rentalOf(rowOf(rec.src, rec.acct, rec.prod), rec.rental)
        if r.lease and r.auto.why == "lapsed_terms" then r.lease.lapsed = rec.lapsed end
    end
    if #acts == 0 and #offs == 0 and #lines > 0 and journal.needSeq == 0 then truncateJournal() end
    return true
end

-- ---------- snapshot ----------

local function systemBlock(modId, spec)
    if spec == nil then return "unloaded" end
    local src = G.source(modId)
    if src == nil then return "unloaded" end
    if not src.enabled then return "source_disabled" end
    if journal.state ~= "ok" then return "journal" end
    return nil
end

local function balancesOf(username, plan)
    local out = {}
    local ids = { plan.permanentCurrency, plan.rentalCurrency }
    for _, id in ipairs(ids) do
        if out[id] == nil and EC.CURRENCIES[id] then out[id] = L.getBalance(username, id) end
    end
    return out
end

-- ---------- refund judgement (E.refund, the admin order list and the snapshot share it) ----------

-- Why order `o` of `row` cannot be refunded now, or nil: "refunded" | "not_refundable" |
-- "refund_not_latest". The permanent units must still be held; a rental order must be its rental's
-- pending payment, or its latest period with nothing pending, or - the rental already pruned - the
-- newest order of that rental still in the ring.
local function refundBlock(row, o)
    if o.st == "refunded" then return "refunded" end
    if o.kind == "permanent" then
        if (row.perm or 0) < o.q then return "not_refundable" end
        return nil
    end
    if o.rental == nil then return "refund_not_latest" end
    local r = rentalOf(row, o.rental)
    if r then
        if (r.pend and r.pend.o == o.id) or (r.lease and r.lease.last == o.id and not r.pend) then return nil end
        return "refund_not_latest"
    end
    for _, other in ipairs(row.orders or {}) do
        if other.rental == o.rental then
            if other.id ~= o.id then return "refund_not_latest" end
            break
        end
    end
    return nil
end

-- What refunding a refundable order does: "units" (permanent units back), "cancel" (a new rental
-- not started yet goes), "previous" (the rental is back to the period before, paid until the second
-- value: a refunded pending renewal keeps the running period), "remove" (a one-period rental goes),
-- "money" (the rental was already pruned: money only).
local function refundEffect(row, o)
    if o.kind == "permanent" then return "units" end
    local r = rentalOf(row, o.rental)
    if not r then return "money" end
    if r.pend and r.pend.o == o.id then
        if r.lease then return "previous", r.lease.paidUntil end
        return "cancel"
    end
    if o.prev then return "previous", o.prev.paidUntil end
    return "remove"
end

-- The refund facts of one order as a list shows them: refundable, effect, previousUntil, and the
-- 1-based number of its rental in the row (nil once the rental is gone).
local function refundFacts(row, o)
    local refundable = refundBlock(row, o) == nil
    local effect, previousUntil = nil, nil
    if refundable then effect, previousUntil = refundEffect(row, o) end
    local _, rentalNo = nil, nil
    if o.rental ~= nil then _, rentalNo = rentalOf(row, o.rental) end
    return refundable, effect, previousUntil, rentalNo
end

local function orderView(o, w, ds, row)
    local v = { orderId = o.id, kind = o.kind, quantity = o.q, amount = o.amt, currency = o.cur,
        termsRevision = o.tr, status = o.st, paid = true, at = o.ts, renewal = o.renewal, rental = o.rental,
        periods = o.kind == "rental" and (o.periods or 1) or nil,
        auto = o.auto, activatedAt = o.activatedAt, txId = o.tx,
        durable = { status = verdict(o, w), source = ds.source, seq = ds.seq } }
    v.refundable, v.refundEffect, v.previousUntil, v.rentalNo = refundFacts(row, o)
    -- the admin who refunded is the audit's, never the player's (rf.by stays in ModData)
    if o.rf then
        v.refund = { amount = o.rf.amt, at = o.rf.ts, txId = o.rf.tx, durable = { status = verdict(o.rf, w) } }
    end
    return v
end

-- One rental's state. `over`: the account holds more rented units than the plan allows now, so no
-- rental can be renewed under the plan as it stands.
local function rentalState(r, plan, now, blocked, over)
    local lease = r.lease
    local state
    if lease and now < lease.paidUntil then
        state = "active"
    elseif lease and now < lease.paidUntil + lease.G then
        state = "grace"
    elseif r.pend then
        state = "pending"
    else
        state = "expired"
    end
    if state == "pending" and blocked == "journal" then return "paused_system" end
    if state == "active" then
        if blocked then return "paused_system" end
        if not plan.rentalEnabled or over then return "paused_terms" end
    end
    return state
end

-- `owed`: an instant product's cancel whose `off` line is not in the journal yet.
local function autoStateOf(r, planRow, w, blocked, over, instant, owed)
    local auto = r.auto
    if auto == nil then return "off" end
    local proven = instant or verdict(auto, w) == "confirmed"
    if not auto.on then return (proven and not owed) and "off" or "pending_off" end
    if blocked then return "paused_system" end
    local plan = planRow.values
    if not planAllows(auto, plan) or over then
        return "paused_terms"
    end
    return proven and "on" or "pending_on"
end

-- What the contract says: the terms of the period it runs (or is paid for), and the money terms its
-- auto-renew consent was given for. `shift`: the product is frozen (`now` is its frozenAt) and this
-- long ago it froze; a rental not over then reads `frozen`, its times as if it thawed now.
local function rentalView(r, planRow, now, w, blocked, over, ref, instant, shift)
    local lease, pend, auto = r.lease, r.pend, r.auto
    local t = lease or pend
    local owed = instant and offOwed[rentalKey(ref, r.id)] == true
    local state = rentalState(r, planRow.values, now, blocked, over)
    local paidUntil = lease and lease.paidUntil
    if shift and state ~= "expired" then
        state, paidUntil = "frozen", paidUntil and paidUntil + shift
    end
    return { id = r.id, quantity = r.q, state = state,
        paidUntil = paidUntil or nil, graceUntil = paidUntil and (paidUntil + lease.G) or nil,
        autoRenew = auto ~= nil and auto.on == true, autoRenewState = autoStateOf(r, planRow, w, blocked, over, instant, owed),
        termsRevision = t and t.tr or nil,
        -- days is one period; amount is what the order that started this term paid for its periods
        terms = t and { price = t.price, amount = t.amt, currency = t.cur, days = t.D / E.DAY_MS,
            periods = t.k or 1, graceHours = t.G / E.HOUR_MS } or nil,
        autoTerms = (auto and auto.on and auto.price) and { price = auto.price, currency = auto.cur,
            days = auto.D / E.DAY_MS } or nil,
        pendingOrderId = pend and pend.o or nil, autoPending = (pend and pend.auto) or nil }
end

local function entitlementView(row, planRow, now, ds, blocked, ref, instant, shift)
    local w = ds.seq
    local out = { revision = 0, permanent = 0, rental = 0, usable = 0, state = "none", pendingQuantity = 0,
        rentalCommitted = 0, rentalsMax = E.RENTALS_MAX, rentals = {},
        durable = { status = "confirmed", source = ds.source, seq = ds.seq, companion = ds.status, journal = journal.state } }
    if row == nil then return out end
    local pendPerm = pendingPermanent(row, w)
    local perm = (row.perm or 0) - pendPerm
    local held = committed(row, now)
    -- a plan row an older version saved may lack the limit (its product is not loaded then)
    local over = held > (planRow.values.rentalLimit or 0)
    local rental, pendRent = 0, 0
    for i, r in ipairs(row.rentals or {}) do
        if leaseLive(r.lease, now) then
            rental = rental + r.q
        elseif r.pend then
            pendRent = pendRent + r.q
        end
        out.rentals[i] = rentalView(r, planRow, now, w, blocked, over, ref, instant, shift)
    end
    out.revision, out.permanent, out.rental, out.usable = row.rev or 0, perm, rental, perm + rental
    out.rentalCommitted, out.pendingQuantity = held, pendPerm + pendRent
    if out.usable > 0 then
        out.state = "active"
    elseif out.pendingQuantity > 0 then
        out.state = "pending"
    end
    -- the newest payment the player started that is not proven saved: a renewal the scheduler
    -- charged is the server's own, never something the player has to look up; an instant product's
    -- payment has nothing to wait for
    for _, o in ipairs(row.orders or {}) do
        if out.lastOrderId == nil then out.lastOrderId = o.id end
        if not instant and out.pendingOrderId == nil and o.st == "paid" and not o.auto and verdict(o, w) ~= "confirmed" then
            out.pendingOrderId = o.id
        end
    end
    if hasPending(row, w, instant) then
        out.durable.status = "pending"
        out.wait = waitInfo(ds)
    end
    if row.notice then
        out.notice = { code = row.notice.code, kind = row.notice.code, at = row.notice.at, error = row.notice.error,
            rental = row.notice.rental }
    end
    return out
end

-- The envelope of the contract, or nil when the product was never seen. Pure read: creates no
-- row, no wallet, nothing in ModData.
local function snapshot(modId, username, productId)
    local planRow = P.row(modId, productId)
    if not planRow then return nil end
    local spec = P.product(modId, productId)
    local instant = spec ~= nil and spec.instant
    local blocked = systemBlock(modId, spec)
    local plan = planRow.values
    local ds, clock = S.durableStatus(), EC.now()
    -- a frozen product's clock stands at frozenAt: units, limits and states as they were then
    local frozenAt = planRow.frozenAt
    local now, shift = frozenAt or clock, frozenAt and math.max(0, clock - frozenAt)
    local row = rowOf(modId, username, productId)
    if not blocked and row and row.rentals and row.rentals[1] and not S.Identity.account(username) then
        blocked = "account_unavailable"
    end
    local env = { ok = true, sourceMod = modId, productId = productId, nameKey = planRow.nameKey,
        instant = instant or nil,
        available = spec ~= nil and blocked ~= "source_disabled" and blocked ~= "unloaded" and not planRow.provisional
            and (plan.permanentEnabled or plan.rentalEnabled),
        plan = P.copy(planRow),
        entitlement = entitlementView(row, planRow, now, ds, blocked, { m = modId, u = username, p = productId }, instant,
            shift),
        balances = balancesOf(username, plan), orders = {} }
    for _, o in ipairs(row and row.orders or {}) do env.orders[#env.orders + 1] = orderView(o, ds.seq, ds, row) end
    return env
end

-- After a complete change: the owner's client gets the envelope, then each consumer listener
-- (isolated; a failure is logged and changes nothing that was committed).
-- Rows belong to login names (the money behind them is the account's, resolved by the ledger).
local function changed(modId, username, productId)
    local player = S.onlineLogin(username)
    if player and S.Identity.account(username) then
        local env = snapshot(modId, username, productId)
        if env then S.reply(player, "entitlement.changed", env) end
    end
    local list = listeners[modId]
    if not list then return end
    for _, fn in ipairs(list) do
        local env = snapshot(modId, username, productId)
        local ok, err = pcall(fn, username, productId, env)
        if not ok then EC.log("entitlement listener of " .. modId .. " failed: " .. tostring(err)) end
    end
end

local function withSnapshot(res, modId, username, productId)
    res.snapshot = snapshot(modId, username, productId)
    return res
end

-- The source's names as the client words them (C.Entitlements.sourceName): its key and the two
-- display languages the client reads. registerSource bounds each name, not how many languages a
-- source sends, so the whole table would leave a reply unbounded.
local function sourceLabel(out, modId)
    local src = G.source(modId)
    local names = src and src.displayName or {}
    out.sourceNameKey = src and src.nameKey or nil
    out.sourceName = (names.CH ~= nil or names.EN ~= nil) and { CH = names.CH, EN = names.EN } or nil
    return out
end

-- ---------- pricing ----------

-- The currency half of the payment gate, shared with a new auto-renew consent (a promise to pay in
-- that currency): nil or the refusal code.
local function currencyGate(src, cur)
    if not src.currencies[cur] then return "currency_not_allowed" end
    local cfg = L.currency(cur)
    if not cfg then return "unknown_currency" end
    -- the ledger only refuses money *into* a disabled currency; paying out of one is policy here
    if not cfg.enabled then return "currency_disabled" end
    return nil
end

-- Every rule a new payment must pass, shared by quote, purchase and auto-renew. `rentalId` names the
-- rental a "rental" payment renews (nil: a new rental); `periods` how many periods it pays (nil: 1,
-- callers have checked it). Returns { kind, q, amt, cur, renewal, rental, periods } or nil, error.
local function priceOf(modId, planRow, row, username, kind, quantity, now, w, rentalId, periods)
    local plan = planRow.values
    if planRow.provisional then return nil, "product_unavailable" end
    local src = G.source(modId)
    if not src then return nil, "product_unavailable" end
    if not src.enabled then return nil, "source_disabled" end
    if L.isFrozen(username) then return nil, "account_frozen" end
    local cur, amt, q, renewal, target
    if kind == "permanent" then
        if not plan.permanentEnabled then return nil, "kind_disabled" end
        if rentalId ~= nil then return nil, "invalid_args" end
        q = quantity == nil and 1 or quantity
        if not isInt(q) or q < 1 or q > E.PERMANENT_QTY_MAX then return nil, "invalid_args" end
        local held = row and row.perm or 0
        if plan.permanentLimit <= 0 or held + q > plan.permanentLimit then return nil, "limit_reached" end
        cur, amt = plan.permanentCurrency, plan.permanentPrice * q
    elseif kind == "rental" then
        if not plan.rentalEnabled then return nil, "kind_disabled" end
        if journal.state ~= "ok" then return nil, "journal_unavailable" end
        if rentalId == nil then
            q = quantity == nil and 1 or quantity
            if not isInt(q) or q < 1 then return nil, "invalid_args" end
            if #(row and row.rentals or {}) >= E.RENTALS_MAX then return nil, "rental_count_limit" end
            if committed(row, now) + q > plan.rentalLimit then return nil, "limit_reached" end
        else
            local r = rentalOf(row, rentalId)
            if not r then return nil, "rental_unknown" end
            if quantity ~= nil and quantity ~= r.q then return nil, "invalid_args" end
            if r.pend then return nil, "lease_pending" end
            -- a renewal keeps the units; over the limit nothing renews until other rentals end
            if committed(row, now, r) + r.q > plan.rentalLimit then return nil, "limit_reached" end
            q, renewal, target = r.q, leaseLive(r.lease, now), r.id
        end
        periods = periods or 1
        cur, amt = plan.rentalCurrency, plan.rentalPrice * q * periods
    else
        return nil, "invalid_args"
    end
    local bad = currencyGate(src, cur)
    if bad then return nil, bad end
    if L.getBalance(username, cur).available < amt then return nil, "insufficient_funds" end
    return { kind = kind, q = q, amt = amt, cur = cur, renewal = renewal == true, rental = target, periods = periods }
end

-- What the row would look like after the payment, for the consumer's own gate.
local function projection(row, kind, q, now, w, rentalId)
    local pendPerm = row and pendingPermanent(row, w) or 0
    local perm = (row and row.perm or 0) - pendPerm
    local rental = rentedLive(row, now)
    local r = rentalId and rentalOf(row, rentalId) or nil
    local adds = kind == "rental" and not (r and leaseLive(r.lease, now))
    return { permanent = perm + pendPerm + (kind == "permanent" and q or 0),
        rental = rental + (adds and q or 0), usable = perm + rental,
        pendingQuantity = pendPerm + q }
end

-- The consumer's validatePurchase: nil when it passes, otherwise the refusal code. A throw fails
-- closed and is logged.
local function consumerCheck(spec, username, kind, q, projected)
    local fn = spec.validatePurchase
    if fn == nil then return nil end
    local ok, pass, reason = pcall(fn, username, spec.id, kind, q, projected)
    if not ok then EC.log("validatePurchase of " .. spec.modId .. "/" .. spec.id .. " failed: " .. tostring(pass)) end
    -- Losing access is not a decision by the source and does not decline an unsubmitted quote.
    if not S.Identity.account(username) then return nil, true end
    if not ok then return "validation_failed" end
    if pass == true then return nil end
    if type(reason) == "string" and #reason <= 32 and string.match(reason, "^[A-Za-z0-9_]+$") then return reason end
    return "purchase_refused"
end

-- ---------- settle (the one path money buys an entitlement) ----------

local function findOrder(modId, username, orderId)
    local byUser = ent.rows[modId]
    local byProduct = byUser and byUser[username]
    for productId, row in pairs(byProduct or {}) do
        for _, o in ipairs(row.orders or {}) do
            if o.id == orderId then return o, productId end
        end
    end
    return nil
end

-- `row` and `terms` must have been read after every callback; nothing below calls out.
-- An instant product's payment takes effect right here (header); any other waits for its save.
local function settle(spec, planRow, username, row, terms, orderId, reasonCode)
    local modId, productId, instant = spec.modId, spec.id, spec.instant
    local now = EC.now()
    local bySource = rowsOf(modId)
    local user = bySource[username] and copyTable(bySource[username]) or {}
    local nextRow = nextRowOf(row)
    local auto = reasonCode == "entitlement_renewal" or nil
    local k = (terms.periods or 1) > 1 and terms.periods or nil
    local order = { id = orderId, kind = terms.kind, q = terms.q, amt = terms.amt, cur = terms.cur,
        tr = planRow.revision, renewal = terms.renewal or nil, st = "paid", auto = auto,
        activatedAt = instant and now or nil, periods = k }
    table.insert(nextRow.orders, 1, order)
    while #nextRow.orders > E.ORDERS_KEEP do table.remove(nextRow.orders) end
    local stamps = { order }
    local lease, continuing = nil, nil
    nextRow.notice = nil
    if terms.kind == "permanent" then
        nextRow.perm = nextRow.perm + terms.q
        if not instant then
            local w = S.durableStatus().seq
            local carry = row and pendingPermanent(row, w) or 0
            local pp = { q = carry + terms.q, o = orderId }
            nextRow.pp = pp
            stamps[2] = pp
        end
    else
        local plan = planRow.values
        local pend = { o = orderId, q = terms.q, price = plan.rentalPrice, D = plan.rentalDays * E.DAY_MS,
            G = plan.graceHours * E.HOUR_MS, R = plan.reminderHours * E.HOUR_MS, cur = terms.cur, amt = terms.amt,
            tr = planRow.revision, k = k, renewal = terms.renewal or nil, auto = auto }
        local r
        if terms.rental then
            local old, i = rentalOf(nextRow, terms.rental)
            if not old then return fail("state_mismatch") end
            r = copyTable(old)
            nextRow.rentals[i] = r
        else
            r = { id = orderId, q = terms.q }
            nextRow.rentals[#nextRow.rentals + 1] = r
        end
        order.rental = r.id
        if instant then
            lease, continuing = nextLeaseOf(pend, r.lease, now)
            order.prev, r.lease = r.lease, lease
            nextRow.notice = { code = continuing and "renewed" or "activated", at = now, rental = r.id }
        else
            r.pend = pend
            stamps[2] = pend
        end
    end
    user[productId] = nextRow
    local res = G.entitlementPost({
        modId = modId, requestId = orderId, reasonCode = reasonCode,
        ref = { type = "entitlement", id = productId }, meta = { kind = terms.kind, qty = terms.q, orderId = orderId },
        postings = {
            { account = username, currency = terms.cur, amount = -terms.amt },
            { account = G.account(modId), currency = terms.cur, amount = terms.amt },
        },
    }, { commit = { into = bySource, key = username, value = user, stamps = stamps }, nameKey = planRow.nameKey })
    if not res.ok then return fail(res.error) end
    if res.duplicate then
        -- that key already paid and published; answer from the ring, never publish again
        local found = findOrder(modId, username, orderId)
        if not found then return fail("state_mismatch") end
        return { ok = true, duplicate = true, orderId = orderId, txId = found.tx }
    end
    local ref = { m = modId, u = username, p = productId }
    wait(ref)
    if lease then trackLease(ref) end
    X.emit("entitlement.order", { sourceMod = modId, username = username, productId = productId, orderId = orderId,
        kind = terms.kind, quantity = terms.q, amount = terms.amt, currency = terms.cur, txId = res.txId,
        termsRevision = planRow.revision, renewal = terms.renewal or nil, rental = order.rental, periods = terms.periods })
    if instant then
        X.emit("entitlement.activated", { sourceMod = modId, username = username, productId = productId, orderId = orderId,
            kind = terms.kind, rental = order.rental, at = now, paidUntil = lease and lease.paidUntil or nil,
            continuing = continuing })
    end
    changed(modId, username, productId)
    return { ok = true, orderId = orderId, txId = res.txId, duplicate = false }
end

-- ---------- quotes ----------

-- A quote leaves unpaid: remembered (bounded) as getOrder's proof, with the refusal if there was one.
local function closeQuote(q, err)
    quotes[q.id] = nil
    if quoteOf[q.key] == q.id then quoteOf[q.key] = nil end
    closedAt = closedAt % E.CLOSED_KEEP + 1
    local old = closedRing[closedAt]
    if old then closed[old] = nil end
    closedRing[closedAt] = q.id
    closed[q.id] = { key = q.key, error = err or q.lastError }
end

-- The next owner must ask for fresh terms, never accept a previous session's quote.
function E.invalidateQuotes(name)
    for _, q in pairs(quotes) do
        if q.u == name then closeQuote(q, "quote_expired") end
    end
end

-- `periods` (rental only, nil: 1): pay that many consecutive periods in this one order.
function E.quote(modId, username, productId, kind, quantity, rental, periods)
    if not ent or (type(username) == "string" and not S.Identity.account(username)) then return fail("not_ready") end
    if not validMod(modId) or not validUser(username) or not validProduct(productId)
        or (rental ~= nil and not validId(rental))
        or (periods ~= nil and (kind ~= "rental" or not isInt(periods) or periods < 1 or periods > E.RENTAL_PERIODS_MAX)) then
        return fail("invalid_args")
    end
    local planRow = P.row(modId, productId)
    if not planRow then return fail("unknown_product") end
    local spec = P.product(modId, productId)
    if not spec then return withSnapshot(fail("product_unavailable"), modId, username, productId) end
    local now, w = EC.now(), S.durableStatus().seq
    local row = rowOf(modId, username, productId)
    local terms, err = priceOf(modId, planRow, row, username, kind, quantity, now, w, rental, periods)
    if not terms then return withSnapshot(fail(err), modId, username, productId) end
    local refusal, lostAccess = consumerCheck(spec, username, terms.kind, terms.q,
        projection(row, terms.kind, terms.q, now, w, terms.rental))
    if lostAccess then return fail("not_ready") end
    if refusal then return withSnapshot(fail(refusal), modId, username, productId) end
    -- the callback may have changed anything: price again from what is there now
    planRow, row = P.row(modId, productId), rowOf(modId, username, productId)
    terms, err = priceOf(modId, planRow, row, username, kind, quantity, now, w, rental, periods)
    if not terms then return withSnapshot(fail(err), modId, username, productId) end
    local k = rowKey(modId, username, productId)
    local old = quoteOf[k] and quotes[quoteOf[k]]
    if old then closeQuote(old, nil) end
    local id = S.newId()
    local q = { id = id, key = k, m = modId, u = username, p = productId, kind = terms.kind, q = terms.q,
        amt = terms.amt, cur = terms.cur, tr = planRow.revision, rev = row and row.rev or 0,
        renewal = terms.renewal, rental = terms.rental, periods = terms.periods, expiresAt = now + E.QUOTE_TTL_MS }
    quotes[id], quoteOf[k] = q, id
    return withSnapshot({ ok = true, quote = { id = id, orderId = id, kind = q.kind, quantity = q.q, currency = q.cur,
        amount = q.amt, termsRevision = q.tr, expiresAt = q.expiresAt, ttlMs = E.QUOTE_TTL_MS, renewal = q.renewal,
        rental = q.rental, periods = q.periods } },
        modId, username, productId)
end

function E.purchase(modId, username, orderId)
    if not ent or (type(username) == "string" and not S.Identity.settlementReady(username)) then return fail("not_ready") end
    if not validMod(modId) or not validUser(username) or not validId(orderId) then return fail("invalid_args") end
    local q = quotes[orderId]
    if q == nil or q.u ~= username or q.m ~= modId then
        local found, productId = findOrder(modId, username, orderId)
        if found then
            return withSnapshot({ ok = true, duplicate = true, orderId = orderId, txId = found.tx }, modId, username, productId)
        end
        return fail("quote_unknown")
    end
    if not S.Identity.account(username) then return fail("not_ready") end
    local productId = q.p
    local now = EC.now()
    if now > q.expiresAt then
        closeQuote(q, nil)
        return withSnapshot(fail("quote_expired"), modId, username, productId)
    end
    local spec = P.product(modId, productId)
    if not spec then return withSnapshot(fail("product_unavailable"), modId, username, productId) end
    local w = S.durableStatus().seq
    local refusal, lostAccess = consumerCheck(spec, username, q.kind, q.q,
        projection(rowOf(modId, username, productId), q.kind, q.q, now, w, q.rental))
    if lostAccess then return fail("not_ready") end
    if refusal then
        q.lastError = refusal
        return withSnapshot(fail(refusal), modId, username, productId)
    end
    -- read everything again after the callback: the quote, the plan, the row (CAS)
    q = quotes[orderId]
    if q == nil or q.u ~= username or q.m ~= modId then return fail("quote_unknown") end
    local planRow = P.row(modId, productId)
    if not planRow or planRow.revision ~= q.tr then
        closeQuote(q, "stale_terms")
        return withSnapshot(fail("stale_terms"), modId, username, productId)
    end
    local row = rowOf(modId, username, productId)
    if (row and row.rev or 0) ~= q.rev then
        closeQuote(q, "stale_quote")
        return withSnapshot(fail("stale_quote"), modId, username, productId)
    end
    local terms, err = priceOf(modId, planRow, row, username, q.kind, q.q, now, w, q.rental, q.periods)
    if terms and (terms.amt ~= q.amt or terms.cur ~= q.cur or terms.q ~= q.q or terms.renewal ~= q.renewal
        or terms.rental ~= q.rental or terms.periods ~= q.periods) then
        terms, err = nil, "stale_quote"
    end
    if not terms then
        q.lastError = err
        if err == "stale_quote" then closeQuote(q, err) end
        return withSnapshot(fail(err), modId, username, productId)
    end
    local res = settle(spec, planRow, username, row, terms, orderId, "entitlement_purchase")
    if not res.ok then
        q.lastError = res.error
        return withSnapshot(res, modId, username, productId)
    end
    quotes[orderId] = nil
    if quoteOf[q.key] == orderId then quoteOf[q.key] = nil end
    return withSnapshot(res, modId, username, productId)
end

-- ---------- reads ----------

function E.getEntitlement(modId, username, productId)
    if not ent or (type(username) == "string" and not S.Identity.settlementReady(username)) then return fail("not_ready") end
    if not validMod(modId) or not validUser(username) or not validProduct(productId) then return fail("invalid_args") end
    local env = snapshot(modId, username, productId)
    if env then return env end
    if G.source(modId) == nil and ent.plans[modId] == nil then return fail("unknown_source") end
    return fail("unknown_product")
end

-- Known with a status (paid / refunded) only for orders in the row's ring; known as proven not paid
-- only with evidence for this very row (FINAL 10): a quote this process issued for it and closed
-- unpaid (the bounded ring). Anything else - another row's order, a quote past the ring, a live
-- quote, or a missing order across a restart - is unknown. An instant product's reply says so
-- (`instant`): its paid / refunded orders took effect when committed, there is no save to wait for.
function E.getOrder(modId, username, productId, orderId)
    if not ent or (type(username) == "string" and not S.Identity.settlementReady(username)) then return fail("not_ready") end
    if not validMod(modId) or not validUser(username) or not validProduct(productId) or not validId(orderId) then
        return fail("invalid_args")
    end
    if not P.row(modId, productId) then return fail("unknown_product") end
    local spec = P.product(modId, productId)
    local instant = (spec ~= nil and spec.instant) or nil
    local function reply(res)
        res.instant = instant
        return withSnapshot(res, modId, username, productId)
    end
    local ds = S.durableStatus()
    local row = rowOf(modId, username, productId)
    for _, o in ipairs(row and row.orders or {}) do
        if o.id == orderId then
            return reply({ ok = true, known = true, order = orderView(o, ds.seq, ds, row) })
        end
    end
    local k = rowKey(modId, username, productId)
    local unknown = { orderId = orderId, durable = { status = "unknown", source = ds.source, seq = ds.seq } }
    local q = quotes[orderId]
    if q and q.key == k and EC.now() <= q.expiresAt then
        return reply({ ok = true, known = false, quoteState = "active", order = unknown })
    end
    local c = closed[orderId]
    if c and c.key == k then
        -- a quote this process issued for this very source/account/product and closed unpaid
        return reply({ ok = true, known = true, order = { orderId = orderId, status = c.error and "declined" or "unsubmitted",
            paid = false, final = true, error = c.error, durable = { status = "confirmed", source = ds.source, seq = ds.seq } } })
    end
    return reply({ ok = true, known = false, order = unknown })
end

-- ---------- auto-renew consent ----------

function E.setAutoRenew(modId, username, productId, enabled, expectedRevision, termsRevision, rentalId)
    if not ent or (type(username) == "string" and (not S.Identity.settlementReady(username)
        or (enabled and not S.Identity.account(username)))) then return fail("not_ready") end
    if not validMod(modId) or not validUser(username) or not validProduct(productId)
        or type(enabled) ~= "boolean" or not isInt(expectedRevision) or not validId(rentalId) then
        return fail("invalid_args")
    end
    local planRow = P.row(modId, productId)
    if not planRow then return fail("unknown_product") end
    local row = rowOf(modId, username, productId)
    local r = rentalOf(row, rentalId)
    if not r then return withSnapshot(fail("rental_unknown"), modId, username, productId) end
    local rev, auto = row.rev or 0, r.auto
    local ref = { m = modId, u = username, p = productId }
    local k = rentalKey(ref, r.id)
    local now = EC.now()
    if not enabled then
        -- a cancel that is journaled (or saved) is done; one whose line is still owed writes it again
        if not auto or (not auto.on and not offOwed[k]) then
            return withSnapshot({ ok = true, duplicate = true }, modId, username, productId)
        end
        -- source state, terms, a freeze or a currency never block a cancel, but it must name a revision
        -- that already showed this consent generation: a stale cancel cannot switch off a newer consent
        if auto.on and (expectedRevision < (auto.rev or 0) or expectedRevision > rev) then
            return withSnapshot(fail("stale_revision"), modId, username, productId)
        end
        if not G.takeCall(modId) then return withSnapshot(fail("rate_limited"), modId, username, productId) end
        local switched = auto.on
        local done = consentOff(ref, row, r, "cancelled", now)
        if switched then
            X.emit("entitlement.autorenew", { sourceMod = modId, username = username, productId = productId,
                rental = r.id, on = false, gen = auto.gen })
        end
        changed(modId, username, productId)
        -- stopped in this process either way, but without the line a crash before the next save brings
        -- the saved consent back: not reported as done (the snapshot says pending_off, journal_blocked)
        if not done then return withSnapshot(fail("journal_unavailable"), modId, username, productId) end
        return withSnapshot({ ok = true }, modId, username, productId)
    end
    if expectedRevision ~= rev then return withSnapshot(fail("stale_revision"), modId, username, productId) end
    if not isInt(termsRevision) then return fail("invalid_args") end
    if not P.product(modId, productId) or planRow.provisional then
        return withSnapshot(fail("product_unavailable"), modId, username, productId)
    end
    -- the owed line of the last cancel names this generation: no new consent before it is written
    if offOwed[k] then return withSnapshot(fail("journal_unavailable"), modId, username, productId) end
    local src = G.source(modId)
    if not src or not src.enabled then return withSnapshot(fail("source_disabled"), modId, username, productId) end
    local plan = planRow.values
    if not plan.rentalEnabled or not plan.autoRenewAllowed then
        return withSnapshot(fail("autorenew_not_allowed"), modId, username, productId)
    end
    -- a consent is a promise to pay: the account and currency gate of the payments it allows
    if L.isFrozen(username) then return withSnapshot(fail("account_frozen"), modId, username, productId) end
    local bad = currencyGate(src, plan.rentalCurrency)
    if bad then return withSnapshot(fail(bad), modId, username, productId) end
    if termsRevision ~= planRow.revision then return withSnapshot(fail("stale_terms"), modId, username, productId) end
    if not (leaseLive(r.lease, now) or r.pend) then return withSnapshot(fail("no_lease"), modId, username, productId) end
    if auto and auto.on and sameTerms(auto, plan) then return withSnapshot({ ok = true, duplicate = true }, modId, username, productId) end
    if cooldown[k] and now < cooldown[k] then return withSnapshot(fail("rate_limited"), modId, username, productId) end
    if not G.takeCall(modId) then return withSnapshot(fail("rate_limited"), modId, username, productId) end
    row.rev = rev + 1
    r.auto = { on = true, gen = (auto and auto.gen or 0) + 1, price = plan.rentalPrice, cur = plan.rentalCurrency,
        D = plan.rentalDays * E.DAY_MS, tr = termsRevision, rev = row.rev, epoch = root.meta.epoch, seq = S.nextSeq(), at = now }
    -- the player agreed to the terms as they are: nothing told about the old consent stands
    if r.lease then r.lease.told, r.lease.hush = nil, nil end
    toldTo[k] = nil
    cooldown[k] = now + E.CONSENT_COOLDOWN_MS
    wait(ref)
    X.emit("entitlement.autorenew", { sourceMod = modId, username = username, productId = productId, rental = r.id,
        on = true, gen = r.auto.gen, termsRevision = termsRevision })
    changed(modId, username, productId)
    return withSnapshot({ ok = true }, modId, username, productId)
end

-- ---------- refund ----------

-- The exact reversal of one paid order still in the row's ring, at most its amount, once. The units
-- leave in the same commit as the money: permanent units, a rental's pending payment (with the
-- rental itself when it never started) or its latest period (back to the one before, or the rental
-- goes); a rental that already ended and was pruned gives the money back only, for its newest
-- order (refundBlock / refundEffect). Outside the ring an order needs manual reconciliation.
-- opts = { reason, actor?, amount? } (actor defaults to the source).
function E.refund(modId, username, productId, orderId, opts)
    if not ent or (type(username) == "string" and not S.Identity.settlementReady(username)) then return fail("not_ready") end
    if not validMod(modId) or not validUser(username) or not validProduct(productId) or not validId(orderId) then
        return fail("invalid_args")
    end
    opts = type(opts) == "table" and opts or {}
    local reason = opts.reason
    if type(reason) ~= "string" or reason == "" or string.find(reason, "%c") then return fail("invalid_args") end
    local actor = type(opts.actor) == "string" and opts.actor or modId
    local row = rowOf(modId, username, productId)
    local idx, o = nil, nil
    for i, cand in ipairs(row and row.orders or {}) do
        if cand.id == orderId then idx, o = i, cand end
    end
    if not o then return withSnapshot(fail("unknown_order"), modId, username, productId) end
    local block = refundBlock(row, o)
    if block == "refunded" then
        return withSnapshot({ ok = true, duplicate = true, orderId = orderId, txId = o.rf and o.rf.tx }, modId, username, productId)
    end
    local amount = opts.amount == nil and o.amt or opts.amount
    if not isInt(amount) or amount < 1 or amount > o.amt then return fail("invalid_args") end
    if block then return withSnapshot(fail(block), modId, username, productId) end
    local now, w = EC.now(), S.durableStatus().seq
    local nextRow = nextRowOf(row)
    local rf = { amt = amount, by = actor, reason = string.sub(reason, 1, 64) }
    local refunded = copyTable(o)
    refunded.st, refunded.rf, refunded.prev = "refunded", rf, nil
    nextRow.orders[idx] = refunded
    local stamps = { rf }
    if o.kind == "permanent" then
        nextRow.perm = nextRow.perm - o.q
        if row.pp and verdict(row.pp, w) ~= "confirmed" and verdict(o, w) ~= "confirmed" then
            local left = row.pp.q - math.min(row.pp.q, o.q)
            local pp = nil
            if left > 0 then
                pp = copyTable(row.pp)
                pp.q = left
            end
            nextRow.pp = pp
        end
    else
        local r, i = rentalOf(row, o.rental)
        if r then
            local nr = copyTable(r)
            if r.pend and r.pend.o == orderId then
                nr.pend = nil
            else
                nr.lease = o.prev      -- the latest period (refundBlock): back to the one before
            end
            if r.auto and r.auto.on then
                nr.auto = { on = false, gen = r.auto.gen, tr = r.auto.tr, rev = nextRow.rev, why = "refunded", at = now }
                stamps[#stamps + 1] = nr.auto
            end
            if nr.lease == nil and nr.pend == nil then
                table.remove(nextRow.rentals, i)
            else
                nextRow.rentals[i] = nr
            end
        end
    end
    nextRow.notice = { code = "refunded", at = now }
    local bySource = rowsOf(modId)
    local user = copyTable(bySource[username])
    user[productId] = nextRow
    local res = G.entitlementPost({
        modId = modId, requestId = "rf:" .. orderId, reasonCode = "entitlement_refund",
        ref = { type = "entitlement_order", id = string.sub(orderId, 1, G.REF_ID_MAX) },
        meta = { productId = productId, orderId = string.sub(orderId, 1, G.META_VALUE_MAX) },
        postings = {
            { account = G.account(modId), currency = o.cur, amount = -amount },
            { account = username, currency = o.cur, amount = amount },
        },
    }, { commit = { into = bySource, key = username, value = user, stamps = stamps }, reversal = o.amt,
        nameKey = (P.row(modId, productId) or {}).nameKey })
    if not res.ok then return withSnapshot(fail(res.error), modId, username, productId) end
    if res.duplicate then
        local found = findOrder(modId, username, orderId)
        if not found or found.st ~= "refunded" then return fail("state_mismatch") end
        return withSnapshot({ ok = true, duplicate = true, orderId = orderId, txId = found.rf and found.rf.tx }, modId, username, productId)
    end
    local ref = { m = modId, u = username, p = productId }
    if o.rental then toldTo[rentalKey(ref, o.rental)] = nil end   -- consent off or rental gone: nothing left to repeat
    if #nextRow.rentals > 0 then trackLease(ref) end
    wait(ref)
    X.audit({ action = "entitlement.refund", target = username, sourceMod = modId, productId = productId, orderId = orderId,
        currency = o.cur, amount = amount, before = o.st, after = "refunded", revision = nextRow.rev, txId = res.txId,
        admin = actor, reason = reason })
    changed(modId, username, productId)
    return withSnapshot({ ok = true, orderId = orderId, txId = res.txId, duplicate = false }, modId, username, productId)
end

-- ---------- frozen products (header) ----------

-- fn(username, row) for every row of one product.
local function eachRow(modId, productId, fn)
    for username, byProduct in pairs(ent.rows[modId] or {}) do
        if byProduct[productId] then fn(username, byProduct[productId]) end
    end
end

-- fn(auto, username) for every consent of one product that is on and could still charge: its
-- rental runs (grace included) or has a payment on the way. A frozen product counts at frozenAt.
-- ponytail: walks every row of the product per preview / setPlan / admin overview; index consents
-- when one product reaches thousands of accounts.
local function eachLiveConsent(modId, productId, fn)
    local pr = P.row(modId, productId)
    local at = pr and pr.frozenAt or EC.now()
    eachRow(modId, productId, function(username, row)
        for _, r in ipairs(row.rentals or {}) do
            local auto = r.auto
            if auto and auto.on == true and (r.pend ~= nil or leaseLive(r.lease, at)) then fn(auto, username) end
        end
    end)
end

-- What replacing plan values `before` with `after` does to the consents of one product: how many
-- the plan would stop charging (and on how many accounts), how many it would charge again.
local function planEffect(modId, productId, before, after)
    local out, seen = { pausedConsents = 0, pausedAccounts = 0, resumedConsents = 0 }, {}
    if not ent then return out end
    eachLiveConsent(modId, productId, function(auto, username)
        local was, will = planAllows(auto, before), planAllows(auto, after)
        if was and not will then
            out.pausedConsents = out.pausedConsents + 1
            local account = S.accountOf(username) or username
            if not seen[account] then
                seen[account] = true
                out.pausedAccounts = out.pausedAccounts + 1
            end
        elseif will and not was then
            out.resumedConsents = out.resumedConsents + 1
        end
    end)
    return out
end

-- Consents of one product the plan as it stands does not charge (the admin overview).
local function pausedNow(modId, productId)
    local pr, n = P.row(modId, productId), 0
    if not (pr and ent) then return 0 end
    eachLiveConsent(modId, productId, function(auto)
        if not planAllows(auto, pr.values) then n = n + 1 end
    end)
    return n
end

-- The registration window closed: a flagged product still not registered stands still from start.
-- Idempotent: one that froze in an earlier start keeps that frozenAt.
local function freezeAbsent()
    for modId, bySource in pairs(ent.plans) do
        for productId, pr in pairs(bySource) do
            if pr.frozenAt == nil and standsStill(modId, productId) then
                pr.frozenAt = startedAt
                local n = 0
                eachRow(modId, productId, function(username)
                    n = n + 1
                    changed(modId, username, productId)
                end)
                EC.log("entitlement product " .. modId .. "/" .. productId .. " not registered: rentals frozen ("
                    .. n .. " accounts)")
                X.emit("entitlement.freeze", { sourceMod = modId, productId = productId, frozenAt = startedAt, accounts = n })
                X.audit({ action = "entitlement.freeze", target = modId .. "/" .. productId, admin = "SYSTEM",
                    frozenAt = startedAt, accounts = n })
            end
        end
    end
end

local function shifted(lease, d)
    local out = copyTable(lease)
    out.start, out.paidUntil = lease.start and lease.start + d, lease.paidUntil + d
    return out
end

-- The product registered again: every period of its rentals (and each earlier one a refund goes back
-- to) moves by the time it stood still, so each rental keeps the time it had left. Consents, reminders
-- and phases stay as they were. A clock set back moves nothing.
local function thaw(modId, productId)
    local pr = P.row(modId, productId)
    if not (pr and pr.frozenAt) then return end
    local frozenAt, n = pr.frozenAt, 0
    local d = math.max(0, EC.now() - frozenAt)
    pr.frozenAt = nil
    eachRow(modId, productId, function(username, row)
        for _, r in ipairs(row.rentals or {}) do
            if r.lease then r.lease = shifted(r.lease, d) end
        end
        for i, o in ipairs(row.orders or {}) do
            if o.prev then
                local c = copyTable(o)
                c.prev = shifted(o.prev, d)
                row.orders[i] = c
            end
        end
        n = n + 1
        changed(modId, username, productId)
    end)
    dirty = true             -- an activation held while it was absent runs on the next tick
    EC.log("entitlement product " .. modId .. "/" .. productId .. " registered again: rentals moved by "
        .. d .. " ms (" .. n .. " accounts)")
    X.emit("entitlement.thaw", { sourceMod = modId, productId = productId, frozenAt = frozenAt, shiftMs = d, accounts = n })
    X.audit({ action = "entitlement.thaw", target = modId .. "/" .. productId, admin = "SYSTEM",
        frozenAt = frozenAt, shiftMs = d, accounts = n })
end

-- ---------- registration and the source's plan (bound to a source by the handle) ----------

function E.registerProduct(modId, spec)
    local res = P.register(modId, spec)
    if res.ok and ent then
        rowsOf(modId)
        thaw(modId, spec.id)
    end
    return res
end

-- The plan belongs to the source (ECEntitlementPlans): setPlan(productId, values, opts),
-- previewPlan(productId, values), getPlan(productId), setPlanSource(productId, { file?, problem? }).
E.setPlan, E.previewPlan, E.getPlan, E.setPlanSource = P.set, P.preview, P.get, P.setSource
P.effectOf = planEffect

function E.onEntitlementChanged(modId, fn)
    if type(fn) ~= "function" then return fail("invalid_args") end
    local list = listeners[modId]
    if not list then
        list = {}
        listeners[modId] = list
    end
    for _, have in ipairs(list) do
        if have == fn then return { ok = true } end
    end
    list[#list + 1] = fn
    return { ok = true }
end

-- ---------- scheduler ----------

-- What the player is told about a consent the plan stopped charging (a changed rent, currency or
-- period, rentals stopped, auto-renew no longer allowed): each stage once per period, plus the
-- current stage once per new login while it stays paused (below). lease.told (bookkeeping of this
-- lease only, like phase / reminded) is the highest stage the owner heard; a new period starts
-- with none. Stages: 1 paused, 2 inside the reminder window,
-- 3 due and not renewed, 4 half of grace gone. A player told it is paused hears once that it
-- resumed when the plan offers the agreed terms again. The lapse itself is told by tellEnded once
-- the rental left the row. Only an owner who is online and
-- placed in the world is told (a toast during the loading screen is lost); the next visit tries
-- again, so an offline owner hears the stage reached by then after login. Each new login hears the
-- current stage once more until the owner agrees, pays by hand (lease.hush), switches auto-renew
-- off or the rental lapses (user 2026-11-16); a login is a player object not told yet (toldTo, RAM:
-- a restart or a respawn counts as one; cleared wherever the consent goes off, is given again or refunded).
-- ponytail: one toast per rental (at most E.RENTALS_MAX per product per visit); aggregate if
-- hosts sell many small rentals.
local TOLD_CODE = { "paused", "paused", "due", "due" }
-- The plan stopped auto-renew itself (rentals off or auto-renew not allowed): agreeing again cannot help.
local function renewStopped(plan)
    return not (plan.rentalEnabled == true and plan.autoRenewAllowed == true)
end
-- `seen` is shared by the rentals of one row (one owner): the online lookup runs once per visit.
local function ownerPlaced(ref, seen)
    if seen.player == nil then seen.player = S.onlineLogin(ref.u) or false end
    local player = seen.player
    if not player or not S.Identity.account(ref.u) then return nil end
    local ok, placed = pcall(function() return player:getCurrentSquare() ~= nil end)
    return ok and placed and player or nil
end
local function tellPaused(ref, r, planRow, now, seen)
    local lease, auto = r.lease, r.auto
    if r.pend then return end                       -- a payment on the way: its period says the rest
    local k = rentalKey(ref, r.id)
    if not (auto and auto.on) then
        lease.told, lease.hush, toldTo[k] = nil, nil, nil
        return
    end
    local stage = 0                                 -- 0: the plan charges it again
    if planAllows(auto, planRow.values) then
        -- the pause the owner answered by hand is over, whether or not resumed reaches anyone
        lease.hush, toldTo[k] = nil, nil
        if lease.told == nil then return end
    else
        local due = lease.paidUntil
        if now >= due + lease.G then return end   -- termsLapse ends it in this same visit
        if now >= due + lease.G / 2 then
            stage = 4
        elseif now >= due then
            stage = 3
        elseif lease.R > 0 and now >= due - lease.R then
            stage = 2
        else
            stage = 1
        end
    end
    local again = stage > 0 and stage <= (lease.told or 0)
    if again and lease.hush then
        toldTo[k] = nil
        return
    end
    local player = ownerPlaced(ref, seen)
    if not player then
        if seen.player == false then toldTo[k] = nil end   -- offline: the next login is a new object anyway
        return
    end
    if again and toldTo[k] == player then return end
    if stage > 0 then
        lease.told, toldTo[k] = math.max(stage, lease.told or 0), player
    else
        lease.told, lease.hush, toldTo[k] = nil, nil, nil
    end
    local code = TOLD_CODE[stage] or "resumed"
    if stage > 0 and renewStopped(planRow.values) then code = code .. "_off" end
    S.reply(player, "entitlement.notice", sourceLabel({ code = code, sourceMod = ref.m,
        productId = ref.p, nameKey = planRow.nameKey, rental = r.id, paidUntil = lease.paidUntil,
        graceUntil = lease.paidUntil + lease.G }, ref.m))
end

-- "ended" for the rentals the plan lapsed. The rental leaves the row when grace ends whether or not
-- its owner is around (user 2026-11-16: a rental must not stay held for an owner who never comes
-- back); the notice waits here instead, for E.ENDED_KEEP_MS at most, delivered even while the
-- product stands still (it is no use of the product).
local function tellEnded(ref, row, now, seen)
    local keep = {}
    for _, e in ipairs(row.ends) do
        if now - e.at < E.ENDED_KEEP_MS then
            local player = ownerPlaced(ref, seen)
            if player then
                S.reply(player, "entitlement.notice", sourceLabel({ code = e.code, sourceMod = ref.m,
                    productId = ref.p, nameKey = e.nameKey, rental = e.rental, paidUntil = e.paidUntil,
                    graceUntil = e.graceUntil }, ref.m))
            else
                keep[#keep + 1] = e
            end
        end
    end
    row.ends = #keep > 0 and keep or nil
end
local LAPSE_WHY = { limit_reached = "lapsed_limit", account_unavailable = "lapsed_account",
    terms_changed = "lapsed_terms", autorenew_not_allowed = "lapsed_terms" }
local function lapse(ref, row, r, err, now)
    if LAPSE_WHY[err] == "lapsed_terms" then r.lease.lapsed = err end
    -- journaled like a cancel; owed while it cannot be written
    consentOff(ref, row, r, LAPSE_WHY[err] or "lapsed_funds", now)
    row.notice = { code = "renewal_failed", at = now, error = err, rental = r.id }
end

-- At the end of grace a consent the plan no longer charges lapses like one without money, and the
-- rental ends (user 2026-11-15). Before retry waits, system pauses and the save of the consent: the
-- plan alone decides, and a consent that lapsed can never be charged.
local function termsLapse(ref, row, r, planRow, now)
    local auto = r.auto
    if not (auto and auto.on and r.pend == nil and r.lease) or planAllows(auto, planRow.values)
        or now < r.lease.paidUntil + r.lease.G then
        return false
    end
    lapse(ref, row, r, renewStopped(planRow.values) and "autorenew_not_allowed" or "terms_changed", now)
    changed(ref.m, ref.u, ref.p)
    return true
end

-- A rental due now under a consent to the money terms the plan offers now, with no payment pending.
-- The consent must be proven saved, except for an instant product (header).
local function consented(r, planRow, now, w, instant)
    local auto, lease = r.auto, r.lease
    return auto ~= nil and auto.on == true and r.pend == nil and lease ~= nil and now >= lease.paidUntil
        and (instant or verdict(auto, w) == "confirmed") and planAllows(auto, planRow.values)
end

-- One consented renewal attempt for a rental that is due (auto on, no pending payment).
local function tryRenew(ref, row, r, now, w)
    local id = r.id
    local k = rentalKey(ref, id)
    if nextRetry[k] and now < nextRetry[k] then return end
    local spec, planRow = P.product(ref.m, ref.p), P.row(ref.m, ref.p)
    if not planRow or systemBlock(ref.m, spec) then
        nextRetry[k] = now + E.SYSTEM_RETRY_MS
        return
    end
    -- paused_terms: the snapshot says so; nothing is charged on terms nobody agreed to
    if not consented(r, planRow, now, w, spec.instant) then return end
    local rev, auto = row.rev, r.auto
    local terms, err = priceOf(ref.m, planRow, row, ref.u, "rental", nil, now, w, id)
    if terms then
        local lostAccess
        err, lostAccess = consumerCheck(spec, ref.u, "rental", terms.q, projection(row, "rental", terms.q, now, w, id))
        if lostAccess then return end
        if err == nil then
            -- the callback may have changed anything (cancelled and consented again, paid, switched the
            -- source off): charge only the very row revision, consent and terms it was asked about
            spec, planRow, row = P.product(ref.m, ref.p), P.row(ref.m, ref.p), rowOf(ref.m, ref.u, ref.p)
            r = rentalOf(row, id)
            w = S.durableStatus().seq
            if not row or not r or row.rev ~= rev or r.auto ~= auto or not planRow or systemBlock(ref.m, spec)
                or not consented(r, planRow, now, w, spec.instant) then
                return
            end
            terms, err = priceOf(ref.m, planRow, row, ref.u, "rental", nil, now, w, id)
            if terms then
                local res = settle(spec, planRow, ref.u, row, terms, S.newId(), "entitlement_renewal")
                if res.ok then
                    nextRetry[k] = nil
                    return
                end
                err = res.error
            end
        end
    end
    if err == "rate_limited" then return end
    row = rowOf(ref.m, ref.u, ref.p)
    r = rentalOf(row, id)
    if not r or not r.lease then return end
    if err == "insufficient_funds" or err == "limit_reached" then
        -- over the limit waits like missing money (another rental may end first); at the end of grace
        -- the consent lapses and this rental ends
        if now >= r.lease.paidUntil + r.lease.G then
            lapse(ref, row, r, err, now)
        else
            nextRetry[k] = now + E.FUNDS_RETRY_MS
            row.notice = { code = "renewal_failed", at = now, error = err, rental = id }
        end
    else
        nextRetry[k] = now + E.SYSTEM_RETRY_MS
        row.notice = { code = "renewal_failed", at = now, error = err, rental = id }
    end
    changed(ref.m, ref.u, ref.p)
end

-- A rental that ended for good: past grace, nothing paid on the way, no consent that could still
-- charge it (off and proven saved, no off line owed). Nothing is left to show or to renew. An
-- instant product's off consent needs no save: its off line is in the journal, so a crash brings
-- the rental back with the line that switches it off again, and it ends again.
local function ended(ref, r, now, w, instant)
    if r.pend or leaseLive(r.lease, now) then return false end
    local auto = r.auto
    if auto and (auto.on or (not instant and verdict(auto, w) ~= "confirmed")) then return false end
    return not offOwed[rentalKey(ref, r.id)]
end

-- The lapse of rental `r`, owed to its owner once it left the row (tellEnded).
local function endedNotice(ref, row, r, now)
    if not (r.auto and r.auto.why == "lapsed_terms" and r.lease and r.lease.lapsed) then return end
    local planRow = P.row(ref.m, ref.p)
    local ends = row.ends or {}
    ends[#ends + 1] = { rental = r.id, at = now, paidUntil = r.lease.paidUntil, graceUntil = r.lease.paidUntil + r.lease.G,
        code = r.lease.lapsed == "autorenew_not_allowed" and "ended_off" or "ended",
        nameKey = planRow and planRow.nameKey or nil }
    row.ends = ends
end

-- Notices for phase changes and the reminder, then a due renewal, rental by rental; rentals that
-- ended for good leave the row. Returns whether the row still needs scanning.
local function visitLease(ref, now, w)
    local row = rowOf(ref.m, ref.u, ref.p)
    if not row or not row.rentals or (#row.rentals == 0 and row.ends == nil) then return false end
    if not S.Identity.settlementReady(ref.u) then return true end
    local seen = {}
    if standsStill(ref.m, ref.p) then   -- frozen, or not registered yet: the rentals are kept as is
        if row.ends then tellEnded(ref, row, now, seen) end   -- the notices are not the product's time
        return #row.rentals > 0 or row.ends ~= nil
    end
    local spec = P.product(ref.m, ref.p)
    local instant = spec ~= nil and spec.instant
    local planRow = P.row(ref.m, ref.p)
    -- a provisional plan stands in for one that no longer validates: it is no new terms to tell or lapse on
    if planRow and planRow.provisional then planRow = nil end
    -- a renewal replaces the row: walk the ids and read the row again for each
    local ids = {}
    for i, r in ipairs(row.rentals) do ids[i] = r.id end
    for _, id in ipairs(ids) do
        row = rowOf(ref.m, ref.u, ref.p)
        local r = rentalOf(row, id)
        local lease = r and r.lease
        if lease then
            local phase = "expired"
            if now < lease.paidUntil then
                phase = "active"
            elseif now < lease.paidUntil + lease.G then
                phase = "grace"
            end
            local code = nil
            if phase ~= lease.phase then
                lease.phase = phase          -- bookkeeping of this lease only, no money, no units
                if phase ~= "active" then code = phase end
            end
            if phase == "active" and lease.R > 0 and now >= lease.paidUntil - lease.R and lease.reminded ~= lease.cycle then
                lease.reminded = lease.cycle
                code = "renewal_due"
            end
            if code then
                row.notice = { code = code, at = now, rental = id }
                changed(ref.m, ref.u, ref.p)
                row = rowOf(ref.m, ref.u, ref.p)   -- listeners run inside changed() and may replace the row
                r = rentalOf(row, id)
            end
            if planRow and r and r.lease then tellPaused(ref, r, planRow, now, seen) end
            local auto = r and r.auto
            local lapsed = planRow ~= nil and r ~= nil and r.lease ~= nil and termsLapse(ref, row, r, planRow, now)
            if not lapsed and auto and auto.on and not r.pend and r.lease and now >= r.lease.paidUntil then
                local eligible = S.Identity.account(ref.u)
                if not eligible and now >= r.lease.paidUntil + r.lease.G then
                    lapse(ref, row, r, "account_unavailable", now)
                    changed(ref.m, ref.u, ref.p)
                elseif eligible and (instant or verdict(auto, w) == "confirmed") then
                    tryRenew(ref, row, r, now, w)
                end
            end
        end
    end
    row = rowOf(ref.m, ref.u, ref.p)
    local kept = {}
    for _, r in ipairs(row.rentals) do
        if ended(ref, r, now, w, instant) then endedNotice(ref, row, r, now) else kept[#kept + 1] = r end
    end
    if #kept ~= #row.rentals then
        -- no money, no units, nothing any quote priced (a renewal of it fails as rental_unknown): no
        -- journal and no new revision, or every open quote of the account would go stale
        row.rentals = kept
        changed(ref.m, ref.u, ref.p)
        row = rowOf(ref.m, ref.u, ref.p)
    end
    if row.ends then tellEnded(ref, row, now, seen) end
    return #row.rentals > 0 or row.ends ~= nil
end

-- Promotions (pp proven saved) and activations (payment proven saved), then a refresh of every
-- row whose durability may have moved.
-- ponytail: walks every waiting row whenever the watermark moves (once a minute at most);
-- index by seq if an uptime ever carries thousands of unsaved rows.
local function settleWaiting(now, w)
    -- listeners may start new payments (which add rows here): walk a fixed copy of the set
    local keys = {}
    for k in pairs(waiting) do keys[#keys + 1] = k end
    for _, k in ipairs(keys) do
        local ref = waiting[k]
        local row = ref and rowOf(ref.m, ref.u, ref.p)
        if row then
            if row.pp and verdict(row.pp, w) == "confirmed" then row.pp = nil end
            for _, r in ipairs(row.rentals or {}) do
                if offOwed[rentalKey(ref, r.id)] then consentOff(ref, row, r, nil, now) end   -- the owed `off` line, again
                if r.pend and verdict(r.pend, w) == "confirmed" and not standsStill(ref.m, ref.p) then
                    startPeriod(ref, row, r, now)
                end
            end
            if not hasPending(row, w) then waiting[k] = nil end
            changed(ref.m, ref.u, ref.p)
        elseif ref then
            waiting[k] = nil
        end
    end
end

function E.onTick()
    if not ent then return end
    local now = EC.now()
    if now - lastStep < E.STEP_MS then return end
    lastStep = now
    if windowOpen and now - startedAt >= E.FREEZE_WINDOW_MS then
        windowOpen = false
        freezeAbsent()
    end
    local w = S.durableStatus().seq
    if journal.state ~= "ok" and now - journal.readAt >= E.JOURNAL_RETRY_MS and loadJournal(now) then dirty = true end
    if w ~= lastW or dirty then
        lastW, dirty = w, false
        settleWaiting(now, w)
    end
    if journal.state == "ok" and journal.lines > 0 and w ~= nil and w >= journal.needSeq then truncateJournal() end
    local expired = {}
    for _, q in pairs(quotes) do
        if now > q.expiresAt then expired[#expired + 1] = q end
    end
    for _, q in ipairs(expired) do closeQuote(q, nil) end
    local n = math.min(E.ROWS_PER_STEP, #leaseRefs)
    for _ = 1, n do
        if cursor > #leaseRefs then cursor = 1 end
        local ref = leaseRefs[cursor]
        if ref == nil then break end
        if visitLease(ref, now, w) then
            cursor = cursor + 1
        else
            leaseSet[rowKey(ref.m, ref.u, ref.p)] = nil
            table.remove(leaseRefs, cursor)
        end
    end
end

-- ---------- lifecycle ----------

function E.init(r)
    root = r
    r.entitlements = r.entitlements or {}
    ent = r.entitlements
    ent.rows = ent.rows or {}
    quotes, quoteOf, closed, closedRing, closedAt, waiting, offOwed = {}, {}, {}, {}, 0, {}, {}
    leaseRefs, leaseSet, cursor, nextRetry, cooldown, toldTo = {}, {}, 1, {}, {}, {}
    journal = { state = "ok", lines = 0, needSeq = 0, readAt = 0 }
    lastStep, lastW, dirty = 0, nil, true
    startedAt, windowOpen = EC.now(), true
    P.init(ent)
    for modId in pairs(ent.plans) do rowsOf(modId) end
    for modId, byUser in pairs(ent.rows) do
        for username, byProduct in pairs(byUser) do
            for productId, row in pairs(byProduct) do
                local ref = { m = modId, u = username, p = productId }
                row.orders = row.orders or {}
                row.rentals = row.rentals or {}
                local leased, paying = false, row.pp ~= nil
                for _, r in ipairs(row.rentals) do
                    leased = leased or r.lease ~= nil
                    paying = paying or r.pend ~= nil
                end
                if leased or row.ends then trackLease(ref) end
                if paying then wait(ref) end
            end
        end
    end
    loadJournal(EC.now())
    -- products registered before ModData was ready come back here (registerProduct thaws the others)
    for modId, bySource in pairs(ent.plans) do
        for productId in pairs(bySource) do
            if P.product(modId, productId) then thaw(modId, productId) end
        end
    end
end

-- Diagnostics for the E2E runner and the admin page. peek returns the live row: read only.
function E.peek(modId, username, productId)
    return rowOf(modId, username, productId)
end

function E.journalStatus()
    return { state = journal.state, lines = journal.lines, needSeq = journal.needSeq }
end

-- Every product this user has a row for (optionally one source / product), as envelopes.
local function accountEntries(username, modId, productId)
    local entries = {}
    for m, byUser in pairs(ent.rows) do
        if modId == nil or m == modId then
            for p in pairs(byUser[username] or {}) do
                if productId == nil or p == productId then entries[#entries + 1] = snapshot(m, username, p) end
            end
        end
    end
    if modId and productId and #entries == 0 then entries[1] = snapshot(modId, username, productId) end
    EC.sortSafe(entries, function(a, b)
        if a.sourceMod ~= b.sourceMod then return a.sourceMod < b.sourceMod end
        return a.productId < b.productId
    end)
    return entries
end

-- ---------- player commands (module MinidoracatEconomy; every reply echoes requestId) ----------

local function requestIdOf(args)
    local id = args.requestId
    if type(id) == "string" and id ~= "" and #id <= G.REQUEST_ID_MAX and not string.find(id, "%c") then return id end
    return nil
end

local function answer(player, command, args, res)
    res.requestId = requestIdOf(args)
    if res.ok == false then
        if res.sourceMod == nil and validMod(args.sourceMod) then res.sourceMod = args.sourceMod end
        if res.productId == nil and validProduct(args.productId) then res.productId = args.productId end
    end
    S.reply(player, command, res)
end

S.handlers["entitlement.state"] = function(player, args)
    answer(player, "entitlement.state", args, E.getEntitlement(args.sourceMod, S.login(player), args.productId))
end

S.handlers["entitlement.quote"] = function(player, args)
    answer(player, "entitlement.quote", args,
        E.quote(args.sourceMod, S.login(player), args.productId, args.kind, args.quantity, args.rental, args.periods))
end

S.handlers["entitlement.purchase"] = function(player, args)
    answer(player, "entitlement.purchase", args, E.purchase(args.sourceMod, S.login(player), args.quoteId))
end

S.handlers["entitlement.autoRenew"] = function(player, args)
    answer(player, "entitlement.autoRenew", args, E.setAutoRenew(args.sourceMod, S.login(player), args.productId,
        args.enabled, args.expectedRevision, args.termsRevision, args.rental))
end

S.handlers["entitlement.order"] = function(player, args)
    answer(player, "entitlement.order", args,
        E.getOrder(args.sourceMod, S.login(player), args.productId, args.orderId))
end

-- Every product of the caller's own login name (rows are per login, never merged across the
-- account's other characters) as its envelope plus the source's name (sourceLabel), for the
-- wallet's entitlement tab. Read only; nobody else's row can be named. `more`: the list was cut at
-- E.LIST_MAX.
S.handlers["entitlement.list"] = function(player, args)
    local res
    if not ent then
        res = fail("not_ready")
    else
        local all = accountEntries(S.login(player))
        local entries = {}
        for i = 1, math.min(#all, E.LIST_MAX) do
            entries[i] = sourceLabel(all[i], all[i].sourceMod)
        end
        res = { ok = true, entries = entries, more = #all > E.LIST_MAX or nil }
    end
    answer(player, "entitlement.list", args, res)
end

-- ---------- admin.entitlements ----------

local function adminAccount(args)
    if not validUser(args.username) then return fail("invalid_args") end
    local modId = validMod(args.sourceMod) and args.sourceMod or nil
    local productId = validProduct(args.productId) and args.productId or nil
    return { ok = true, username = args.username, entries = accountEntries(args.username, modId, productId) }
end

local function adminRefund(player, args)
    local bad, reason = A.reasonError(args.reason)
    if bad then return fail(bad) end
    if not validUser(args.username) or not validMod(args.sourceMod) or not validProduct(args.productId) then
        return fail("invalid_args")
    end
    local res = E.refund(args.sourceMod, args.username, args.productId, args.orderId,
        { actor = S.principal(player), reason = reason })
    res.snapshot = nil
    res.username = args.username
    res.entries = accountEntries(args.username, nil, nil)
    return res
end

-- Newest first: by time, then by order id (string) descending.
local function orderBefore(at, id, cursor)
    return at < cursor.at or (at == cursor.at and id < cursor.id)
end

-- One page of the paid orders of every account (or the filtered ones), newest first, for the admin
-- desk: each row carries the refund judgement E.refund would make now. `before = { at, id }` is the
-- last row of the previous page.
local function adminOrders(args)
    if not ent then return fail("not_ready") end
    local username, modId, productId, before = args.username, args.sourceMod, args.productId, args.before
    if (username ~= nil and not validUser(username)) or (modId ~= nil and not validMod(modId))
        or (productId ~= nil and not validProduct(productId)) then
        return fail("invalid_args")
    end
    if before ~= nil and (type(before) ~= "table" or not isInt(before.at) or not validId(before.id)) then
        return fail("invalid_args")
    end
    local w = S.durableStatus().seq
    local found = {}
    for m, byUser in pairs(ent.rows) do
        if modId == nil or m == modId then
            for u, byProduct in pairs(byUser) do
                if username == nil or u == username then
                    for p, row in pairs(byProduct) do
                        if productId == nil or p == productId then
                            for _, o in ipairs(row.orders or {}) do
                                if before == nil or orderBefore(o.ts or 0, o.id, before) then
                                    found[#found + 1] = { m = m, u = u, p = p, row = row, o = o }
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    EC.sortSafe(found, function(a, b)
        local ta, tb = a.o.ts or 0, b.o.ts or 0
        if ta ~= tb then return ta > tb end
        return a.o.id > b.o.id
    end)
    local orders = {}
    for i = 1, math.min(#found, E.ORDERS_PAGE) do
        local f = found[i]
        local o, spec, planRow = f.o, P.product(f.m, f.p), P.row(f.m, f.p)
        local instant = spec ~= nil and spec.instant == true
        local v = { username = f.u, sourceMod = f.m, productId = f.p, nameKey = planRow and planRow.nameKey or nil,
            instant = instant, orderId = o.id, txId = o.tx, kind = o.kind, renewal = o.renewal, auto = o.auto,
            quantity = o.q, amount = o.amt, currency = o.cur, status = o.st, at = o.ts, rental = o.rental,
            periods = o.kind == "rental" and (o.periods or 1) or nil,
            -- a refund is saved (or not) on its own: a product that waits for the save says which
            refund = o.rf and { amount = o.rf.amt, at = o.rf.ts, txId = o.rf.tx,
                durable = (not instant) and { status = verdict(o.rf, w) } or nil } or nil,
            durable = (not instant) and { status = verdict(o, w) } or nil }
        v.refundable, v.refundEffect, v.previousUntil, v.rentalNo = refundFacts(f.row, o)
        orders[i] = v
    end
    return { ok = true, orders = orders, more = #found > E.ORDERS_PAGE,
        filter = { username = username, sourceMod = modId, productId = productId } }
end

-- admin.entitlements {action = "plans" | "account" | "orders" (read) | "refund" (write), ...}. Plans
-- are read only here: the source owns them (setPlan). There is no action that consents to auto-renew
-- for a player.
S.handlers["admin.entitlements"] = function(player, args)
    local action = args.action
    local write = action == "refund"
    local allowed = write and A.isAdmin(player) or (not write and A.canRead(player))
    if not allowed then
        EC.log("admin command admin.entitlements refused for " .. S.claimedName(player) .. " role=" .. A.roleName(player))
        S.reply(player, "admin.entitlements", { ok = false, error = "forbidden", requestId = requestIdOf(args), action = action })
        return
    end
    local res
    if action == "plans" then
        res = { ok = true }
    elseif action == "account" then
        res = adminAccount(args)
    elseif action == "orders" then
        res = adminOrders(args)
    elseif action == "refund" then
        res = adminRefund(player, args)
    else
        res = fail("invalid_args")
    end
    res.action, res.requestId = action, requestIdOf(args)
    res.perms = { read = true, write = A.isAdmin(player) }
    if action == "plans" then
        res.plans = P.list()
        for _, p in ipairs(res.plans) do
            local n = pausedNow(p.sourceMod, p.productId)
            if n > 0 then p.pausedConsents = n end
        end
        res.journal = E.journalStatus()
    end
    S.reply(player, "admin.entitlements", res)
end

-- ---------- wiring ----------

-- A changed plan is public news without anybody's entitlement in it: clients that hold the
-- product read it again.
P.onChanged = function(modId, productId)
    S.broadcast("entitlement.changed", { sourceMod = modId, productId = productId })
end

S.Entitlements = E
S.onInit(E.init)
S.addTick(E.onTick)

-- The facade grows to rev 2 only now that the entitlement half is loaded; `rentals` marks the
-- independent-rentals model (a row holds any number of rentals, see the header); `setPlan` marks
-- source-owned plans (setPlan / getPlan / setPlanSource), instant products and no sandbox mirror.
-- Rev 4 (`freeze`): registerProduct takes freezeWhenAbsent and rentals can read `frozen` (header).
-- Rev 7 (`rentalPeriods`): quote takes `periods`, one order paying that many rental periods.
-- Rev 3 is ECTransfer's and revs 5 and 6 ECCodec's; every module keeps the higher number.
G.API_REVISION = math.max(G.API_REVISION, 7)
if EC.v1 then
    EC.v1.API_REVISION = G.API_REVISION
    EC.v1.RENTAL_PERIODS_MAX = E.RENTAL_PERIODS_MAX
    EC.v1.CAPABILITIES.entitlements = true
    EC.v1.CAPABILITIES.subscriptions = true
    EC.v1.CAPABILITIES.rentals = true
    EC.v1.CAPABILITIES.setPlan = true
    EC.v1.CAPABILITIES.freeze = true
    EC.v1.CAPABILITIES.rentalPeriods = true
end

return E
