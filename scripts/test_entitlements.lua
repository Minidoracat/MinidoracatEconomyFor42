--[[
Generic entitlements (API rev 2) - behaviour scenarios, run by scripts/smoke_harness.lua after every
other scenario. The harness passes its fake PZ globals, clock and `check`; this file loads nothing of
its own. Every check counts toward the harness EXPECTED_ASSERTIONS.

Native boundaries faked here (and only these): the companion's durable.json marker. Money, ModData,
journal file, events and commands all go through the real modules.
]]

local ctx = ...
local check, fire, fakePlayer, lastSent = ctx.check, ctx.fire, ctx.fakePlayer, ctx.lastSent
local EC = MinidoracatEconomy
local S, L, G, E, P = EC.Server, EC.Ledger, EC.Integration, EC.Entitlements, EC.EntitlementPlans
local V = EC.v1
local DAY, HOUR = 86400000, 3600000

local function advance(ms) ctx.setNow(ctx.now() + ms) end

io.write("scenario E1: generic entitlements (API rev 2)\n")

-- ---------- plan defaults ----------
local DEFAULTS = { permanentEnabled = true, permanentCurrency = "survivor", permanentPrice = 1000, permanentLimit = 3,
    rentalEnabled = true, rentalCurrency = "survivor", rentalPrice = 250, rentalLimit = 3, rentalDays = 7,
    graceHours = 24, reminderHours = 24, autoRenewAllowed = true }
local function defaults(over)
    local t = {}
    for k, v in pairs(DEFAULTS) do t[k] = v end
    for k, v in pairs(over or {}) do t[k] = v end
    return t
end

-- ---------- helpers ----------
local function marker(seq)
    local m = S.modData().meta
    ctx.files()[S.DURABLE_FILE] = { lines = { EC.jsonEncode({ realmId = m.realmId, epoch = m.epoch, seq = seq, ts = ctx.now() }) } }
    return S.pollDurable(true)
end
local function confirmAll()                  -- the companion proves this epoch's save up to now
    marker(S.modData().meta.seq)
    advance(1000)
    fire("OnTickEvenPaused")
end
local function cmd(who, name, args)
    advance(600)
    args.requestId = args.requestId or (name .. tostring(ctx.now()))
    fire("OnClientCommand", EC.COMMAND_MODULE, name, who, args)
    local r = lastSent(name)
    return r and r.args or {}
end
local function state() return EC.jsonEncode({ S.modData().entitlements.rows, L.getBalance("ann", "survivor"),
    L.getBalance("MOD:TestVM", "survivor") }) end
local SLOT = { sourceMod = "TestVM", productId = "vehicle_slot" }
local function with(extra)
    local t = { sourceMod = SLOT.sourceMod, productId = SLOT.productId }
    for k, v in pairs(extra) do t[k] = v end
    return t
end
local function planRowIn(list, productId)
    for _, p in ipairs(list or {}) do
        if p.sourceMod == "TestVM" and p.productId == (productId or "vehicle_slot") then return p end
    end
    return nil
end
local function planValues(over)
    local t = {}
    for k, v in pairs(P.row("TestVM", "vehicle_slot").values) do t[k] = v end
    for k, v in pairs(over or {}) do t[k] = v end
    return t
end
local function rent1(e) return (e and e.rentals and e.rentals[1]) or {} end   -- the first rental (view or row)
local function eventsOf(kind)                 -- the events file, after a tick flushed the export queue
    advance(1000)
    fire("OnTickEvenPaused")
    local out = {}
    for _, f in pairs(ctx.files()) do
        for _, line in ipairs(f.lines or {}) do
            if string.find(line, '"type":"' .. kind .. '"', 1, true) then out[#out + 1] = EC.jsonDecode(line) end
        end
    end
    return out
end

-- ---------- a fresh world, two sources with the same product id ----------
ctx.store()[EC.MODDATA_KEY] = nil
ctx.clearFiles()
ctx.clearSent()
advance(61000)
fire("OnServerStarted")

check(V.API_REVISION >= 2 and V.CAPABILITIES.entitlements == true and V.CAPABILITIES.subscriptions == true
    and V.CAPABILITIES.rentals == true and V.CAPABILITIES.setPlan == true and V.CAPABILITIES.post == true,
    "the facade is at least rev 2 with entitlements, independent rentals and source-owned plans; the rev 1 capabilities are unchanged")

local REASONS = { "entitlement_purchase", "entitlement_renewal", "entitlement_refund" }
local vm = V.registerSource({ modId = "TestVM", currencies = { "survivor", "cat" }, reasonCodes = REASONS,
    nameKey = "IGUI_Test_Source", displayName = { EN = "Test VM" } })
local safe = V.registerSource({ modId = "TestSafe", currencies = { "survivor" }, reasonCodes = REASONS })
local bare = V.registerSource({ modId = "TestBare", currencies = { "survivor" }, reasonCodes = { "other" } })
do
    local badKey, badErr = V.registerSource({ modId = "TestBadKey", currencies = { "survivor" }, reasonCodes = REASONS,
        nameKey = "IGUI bad key" })
    local longKey = V.registerSource({ modId = "TestBadKey", currencies = { "survivor" }, reasonCodes = REASONS,
        nameKey = string.rep("K", 97) })
    local listed = {}
    for _, s in ipairs(G.sources()) do listed[s.modId] = s end
    check(vm ~= nil and badKey == nil and badErr == "invalid_args" and longKey == nil and listed.TestBadKey == nil
        and (listed.TestVM or {}).sourceNameKey == "IGUI_Test_Source" and (listed.TestSafe or {}).sourceNameKey == nil,
        "a source may name itself with a translation key; a malformed key is refused and the sources list carries it")
end
check(bare.registerProduct({ id = "slot", nameKey = "K", defaults = defaults() }).field == "reasonCodes.entitlement_purchase",
    "a source that did not declare the entitlement reason codes cannot register a product")
check(vm.registerProduct({ id = "Bad-Id", nameKey = "K", defaults = defaults() }).field == "id"
    and vm.registerProduct({ id = "slot", nameKey = "K", defaults = defaults({ permanentPrice = 0 }) }).field == "defaults.permanentPrice"
    and vm.registerProduct({ id = "slot", nameKey = "K", defaults = defaults({ permanentCurrency = "gold" }) }).ok == false,
    "registration refuses bad ids and invalid defaults")
local withSandbox = vm.registerProduct({ id = "slot", nameKey = "K", defaults = defaults(),
    sandbox = { permanentPrice = "TestVM.PermPrice", revision = "TestVM.PlanRevision" } })
check(withSandbox.ok == false and withSandbox.error == "invalid_args" and withSandbox.field == "sandbox"
    and vm.registerProduct({ id = "slot", nameKey = "K", defaults = defaults(), instant = "yes" }).field == "instant"
    and P.product("TestVM", "slot") == nil,
    "the sandbox mirror is gone: a product that asks for one is refused, so is a non-boolean instant")

local gate = { calls = 0 }
local function validate(username, productId, kind, qty, projected)
    gate.calls = gate.calls + 1
    if gate.reenter then
        local f = gate.reenter
        gate.reenter = nil
        f()
    end
    if gate.throw then error("consumer boom") end
    if gate.refuse then return false, gate.refuse end
    return true
end
local reg = vm.registerProduct({ id = "vehicle_slot", nameKey = "IGUI_Test_Slot", defaults = defaults(),
    validatePurchase = validate })
local reg2 = safe.registerProduct({ id = "vehicle_slot", nameKey = "IGUI_Test_Safe", defaults = defaults({ permanentLimit = 5 }) })
check(reg.ok and reg2.ok and P.row("TestVM", "vehicle_slot").revision == 1
    and P.row("TestVM", "vehicle_slot").lastChange.origin == "defaults",
    "the first plan of a product comes from its defaults as revision 1")

local ann, bob, boss = fakePlayer("ann"), fakePlayer("bob"), fakePlayer("boss")
boss.role = "admin"
ctx.setOnline({ ann, bob, boss })
L.credit("ann", "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-seed-ann", reasonCode = "t" })
L.credit("bob", "survivor", 300, "SYSTEM_MINT", { requestId = "ent-seed-bob", reasonCode = "t" })
local consumerSaw = {}
vm.onEntitlementChanged(function(username, productId, snap) consumerSaw[#consumerSaw + 1] = snap end)

local st = vm.getEntitlement("ann", "vehicle_slot")
check(st.ok and st.entitlement.usable == 0 and st.entitlement.state == "none" and #st.entitlement.rentals == 0
    and st.entitlement.rentalsMax == E.RENTALS_MAX and st.plan.revision == 1 and st.balances.survivor.available == 5000
    and st.available == true,
    "a fresh account reads as none with no rentals")
check(E.peek("TestVM", "carl", "vehicle_slot") == nil and vm.getEntitlement("carl", "vehicle_slot").ok == true
    and E.peek("TestVM", "carl", "vehicle_slot") == nil and vm.getEntitlement("ann", "nope").error == "unknown_product",
    "reading creates no row, and an unknown product is refused")
local unknownSource = cmd(ann, "entitlement.state", { sourceMod = "Nobody", productId = "vehicle_slot", requestId = "rq-1" })
check(unknownSource.ok == false and unknownSource.error == "unknown_source" and unknownSource.requestId == "rq-1",
    "an unknown source is refused and the refusal echoes the requestId")

-- ---------- permanent: quote, atomic purchase, duplicate, isolation ----------
local q1 = cmd(ann, "entitlement.quote", with({ kind = "permanent", quantity = 1 }))
check(q1.ok and q1.quote.orderId == q1.quote.id and q1.quote.amount == 1000 and q1.quote.termsRevision == 1
    and q1.quote.ttlMs == 120000 and L.getBalance("ann", "survivor").available == 5000,
    "a quote fixes the order id and the price and moves nothing")
local seenAtCommit = nil
L.onCommitted(function(ev)
    if seenAtCommit == false and ev.payload and ev.payload.sourceMod == "TestVM" then
        local row = E.peek("TestVM", "ann", "vehicle_slot")
        seenAtCommit = row ~= nil and row.perm == 1 and L.getBalance("ann", "survivor").available == 4000
    end
end)
seenAtCommit = false
local p1 = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q1.quote.id })
local ent1 = p1.snapshot and p1.snapshot.entitlement or {}
check(p1.ok and p1.orderId == q1.quote.orderId and p1.duplicate == false and seenAtCommit == true,
    "money and entitlement switch in one commit: the ledger listener already sees both")
check(L.getBalance("ann", "survivor").available == 4000 and L.getBalance("MOD:TestVM", "survivor").available == 1000
    and ent1.usable == 0 and ent1.permanent == 0 and ent1.pendingQuantity == 1 and ent1.state == "pending"
    and ent1.durable.status == "pending" and ent1.wait.code == "await_restart",
    "a paid unit is pending and not usable until a save is proven")
local lastSnap = consumerSaw[#consumerSaw]
local push = lastSent("entitlement.changed")
check(lastSnap ~= nil and lastSnap.entitlement.pendingQuantity == 1 and push ~= nil and push.player == ann
    and push.args.entitlement.pendingQuantity == 1,
    "the consumer listener and the owner's push come after the commit")
local p1b = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q1.quote.id })
check(p1b.ok and p1b.duplicate == true and p1b.orderId == p1.orderId and L.getBalance("ann", "survivor").available == 4000,
    "resending the same quote answers the same order and charges nothing")
local q2 = cmd(ann, "entitlement.quote", with({ kind = "permanent", quantity = 1 }))
local stolen = cmd(bob, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q2.quote.id })
check(stolen.ok == false and stolen.error == "quote_unknown" and L.getBalance("bob", "survivor").available == 300
    and L.getBalance("ann", "survivor").available == 4000,
    "another player's quote is unknown to them and moves nobody's money")
check(safe.getEntitlement("ann", "vehicle_slot").entitlement.pendingQuantity == 0
    and cmd(ann, "entitlement.purchase", { sourceMod = "TestSafe", quoteId = q2.quote.id }).error == "quote_unknown",
    "a second source with the same product id sees nothing of the first and cannot settle its quotes")

-- ---------- durability: only the companion watermark or a loaded save make it usable ----------
local _, paidSeq = EC.parseId(p1.txId)
marker(paidSeq - 1)
advance(1000)
fire("OnTickEvenPaused")
check(vm.getEntitlement("ann", "vehicle_slot").entitlement.usable == 0, "a watermark below the payment proves nothing")
marker(paidSeq)
advance(1000)
fire("OnTickEvenPaused")
local e2 = vm.getEntitlement("ann", "vehicle_slot").entitlement
check(e2.usable == 1 and e2.permanent == 1 and e2.pendingQuantity == 0 and e2.durable.status == "confirmed"
    and E.peek("TestVM", "ann", "vehicle_slot").pp == nil,
    "the companion watermark over the payment makes the unit usable")

-- ---------- refusals leave nothing behind ----------
local before = state()
local lim = cmd(ann, "entitlement.quote", with({ kind = "permanent", quantity = 3 }))
check(lim.ok == false and lim.error == "limit_reached" and state() == before,
    "the permanent limit counts held units and refuses with no side effect")
S.modData().frozen.ann = { admin = "boss" }
local frozen = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q2.quote.id })
S.modData().frozen.ann = nil
check(frozen.ok == false and frozen.error == "account_frozen" and state() == before,
    "a frozen account cannot buy and nothing changes")
local currencies = S.modData().config.currencies
currencies.survivor = currencies.survivor or {}
currencies.survivor.enabled = false
local disabled = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q2.quote.id })
currencies.survivor.enabled = nil
check(disabled.ok == false and disabled.error == "currency_disabled" and state() == before,
    "paying in a disabled currency is refused with no side effect")
local poor = cmd(bob, "entitlement.quote", with({ kind = "permanent", quantity = 1 }))
check(poor.ok == false and poor.error == "insufficient_funds" and E.peek("TestVM", "bob", "vehicle_slot") == nil,
    "an account that cannot pay gets no quote and no row")
G.setSource("TestVM", { enabled = false }, "boss", "entitlement test")
local off = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q2.quote.id })
local offRead = vm.getEntitlement("ann", "vehicle_slot")
G.setSource("TestVM", { enabled = true }, "boss", "entitlement test")
check(off.ok == false and off.error == "source_disabled" and offRead.ok and offRead.entitlement.usable == 1 and offRead.available == false,
    "a disabled source refuses purchases but still reads the confirmed units")
gate.refuse = "CONFIG_BLOCKED"
local refused = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q2.quote.id })
gate.refuse, gate.throw = nil, true
local thrown = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q2.quote.id })
gate.throw = nil
check(refused.error == "CONFIG_BLOCKED" and thrown.error == "validation_failed" and state() == before,
    "the consumer's refusal code comes back as is and a throwing gate fails closed")
gate.reenter = function() gate.inner = vm.purchase("ann", q2.quote.id) end
local outer = vm.purchase("ann", q2.quote.id)
check(gate.inner ~= nil and gate.inner.ok == true and outer.ok == false and outer.error == "quote_unknown"
    and L.getBalance("ann", "survivor").available == 3000,
    "a gate that re-enters the purchase cannot make one quote pay twice")

-- ---------- order lookups: proven unpaid only when this process can prove it ----------
local q3 = cmd(ann, "entitlement.quote", with({ kind = "permanent", quantity = 1 }))
advance(121000)
local expired = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q3.quote.id })
local o3 = cmd(ann, "entitlement.order", with({ orderId = q3.quote.id }))
check(expired.ok == false and expired.error == "quote_expired" and o3.known == true and o3.order.status == "unsubmitted"
    and o3.order.paid == false and o3.order.final == true,
    "an expired quote cannot pay and its order is proven unsubmitted")
local q4 = cmd(ann, "entitlement.quote", with({ kind = "permanent", quantity = 1 }))
gate.refuse = "NOT_READY"
cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = q4.quote.id })
gate.refuse = nil
advance(121000)
fire("OnTickEvenPaused")
local o4 = vm.getOrder("ann", "vehicle_slot", q4.quote.id)
local op = vm.getOrder("ann", "vehicle_slot", p1.orderId)
check(o4.known == true and o4.order.status == "declined" and o4.order.error == "NOT_READY" and op.known == true
    and op.order.status == "paid" and op.order.paid == true and op.order.durable.status == "confirmed",
    "a refused quote is proven declined; a paid order is known with its durability")
local q5 = vm.quote("ann", "vehicle_slot", "permanent", 1)
local o5 = vm.getOrder("ann", "vehicle_slot", q5.quote.id)
check(o5.known == false and o5.quoteState == "active" and o5.order.durable.status == "unknown",
    "a live quote is unknown, never a refusal")

-- ---------- restarts ----------
advance(1000)
fire("OnServerStarted")
check(vm.getEntitlement("ann", "vehicle_slot").entitlement.usable == 2,
    "a payment the loaded save contains is usable after a restart without any companion")
local saved = proofSnapshot()
local q6 = vm.quote("ann", "vehicle_slot", "permanent", 1)
local p6 = vm.purchase("ann", q6.quote.id)
local paidBalance = L.getBalance("ann", "survivor").available
proofRestartFrom(saved)
local o6 = vm.getOrder("ann", "vehicle_slot", q6.quote.id)
check(p6.ok and paidBalance == 2000 and L.getBalance("ann", "survivor").available == 3000
    and vm.getEntitlement("ann", "vehicle_slot").entitlement.usable == 2 and o6.known == false
    and o6.order.durable.status == "unknown",
    "a crash takes unsaved money and units back together, but a missing order has no ownership proof")
check(vm.getOrder("bob", "vehicle_slot", q6.quote.id).known == false
    and safe.getOrder("ann", "vehicle_slot", q6.quote.id).known == false
    and vm.getOrder("ann", "vehicle_slot", string.match(q6.quote.id, "^(.*):") .. ":999999999").known == false,
    "old global sequence numbers prove neither another row's order nor an unissued order")

-- ---------- rental: activation only after the save, journaled, replayed after crashes ----------
local r1q = cmd(ann, "entitlement.quote", with({ kind = "rental" }))
local r1 = cmd(ann, "entitlement.purchase", { sourceMod = "TestVM", quoteId = r1q.quote.id })
local re1 = r1.snapshot and r1.snapshot.entitlement or {}
check(r1.ok and rent1(re1).state == "pending" and re1.rental == 0 and re1.pendingQuantity == 1
    and rent1(re1).paidUntil == nil and rent1(re1).id == r1.orderId and re1.rentalCommitted == 1,
    "a paid rental waits for the save: no period starts before it is proven")
local savedPaid = proofSnapshot()             -- the world save holds the payment, not the activation
advance(HOUR)                                 -- an hour waiting for the save is not eaten
confirmAll()
local activatedAt = ctx.now()
local ra = vm.getEntitlement("ann", "vehicle_slot").entitlement
local journalLines = ctx.files()[E.JOURNAL_FILE]
check(rent1(ra).state == "active" and ra.rental == 1 and ra.usable == 3 and rent1(ra).paidUntil == activatedAt + 7 * DAY
    and rent1(ra).graceUntil == rent1(ra).paidUntil + DAY and journalLines ~= nil and #journalLines.lines == 1,
    "the period starts at activation after the save, and the activation is journaled first")
local paidUntil1 = rent1(ra).paidUntil
advance(5 * HOUR)
proofRestartFrom(savedPaid)
local rr1 = vm.getEntitlement("ann", "vehicle_slot").entitlement
advance(HOUR)
proofRestartFrom(savedPaid)
fire("OnTickEvenPaused")
local rr2 = vm.getEntitlement("ann", "vehicle_slot").entitlement
check(rent1(rr1).paidUntil == paidUntil1 and rent1(rr2).paidUntil == paidUntil1 and rent1(rr2).state == "active",
    "crashes before the activation is saved replay the journaled time: the period is never extended")
confirmAll()
check(#ctx.files()[E.JOURNAL_FILE].lines == 0 and E.journalStatus().state == "ok",
    "once the activation itself is proven saved the journal is emptied as a whole")

local bq = cmd(bob, "entitlement.quote", with({ kind = "rental" }))
local bp = cmd(bob, "entitlement.purchase", { sourceMod = "TestVM", quoteId = bq.quote.id })
ctx.writerDeny()[E.JOURNAL_FILE] = true
confirmAll()
local bs = vm.getEntitlement("bob", "vehicle_slot").entitlement
local as = vm.getEntitlement("ann", "vehicle_slot").entitlement
check(bp.ok and rent1(bs).state == "paused_system" and bs.rental == 0 and rent1(bs).paidUntil == nil
    and bs.wait.code == "journal_blocked" and as.usable == 3 and E.journalStatus().state == "write_failed",
    "a journal that cannot be written pauses activation instead of starting a period, and confirmed units stay usable")
check(vm.quote("ann", "vehicle_slot", "rental").error == "journal_unavailable",
    "no rental is sold while activation is paused")
ctx.writerDeny()[E.JOURNAL_FILE] = nil
advance(61000)
fire("OnTickEvenPaused")
local bh = vm.getEntitlement("bob", "vehicle_slot").entitlement
check(rent1(bh).state == "active" and rent1(bh).paidUntil == ctx.now() + 7 * DAY and E.journalStatus().state == "ok",
    "after the journal recovers the period starts then, never earlier")

-- ---------- auto-renew: consent, durable consent, one charge per cycle ----------
local st0 = vm.getEntitlement("ann", "vehicle_slot")
local staleConsent = cmd(ann, "entitlement.autoRenew", with({ enabled = true, expectedRevision = st0.entitlement.revision,
    termsRevision = st0.plan.revision - 1, rental = r1.orderId }))
local consent = cmd(ann, "entitlement.autoRenew", with({ enabled = true, expectedRevision = st0.entitlement.revision,
    termsRevision = st0.plan.revision, rental = r1.orderId }))
check(staleConsent.error == "stale_terms" and consent.ok
    and rent1(consent.snapshot and consent.snapshot.entitlement).autoRenewState == "pending_on",
    "consent names the current terms and stays pending until it is saved")
local ann0 = L.getBalance("ann", "survivor").available
local lease0 = rent1(E.peek("TestVM", "ann", "vehicle_slot")).lease
ctx.setNow(lease0.paidUntil + 1000)
fire("OnTickEvenPaused")
check(L.getBalance("ann", "survivor").available == ann0 and rent1(vm.getEntitlement("ann", "vehicle_slot").entitlement).state == "grace",
    "an unsaved consent never charges; the lease enters grace")
confirmAll()
local afterCharge = L.getBalance("ann", "survivor").available
local rs = vm.getEntitlement("ann", "vehicle_slot").entitlement
check(afterCharge == ann0 - 250 and rent1(rs).autoRenewState == "on" and rent1(rs).state == "grace"
    and rent1(rs).pendingOrderId ~= nil,
    "a saved consent charges one period when due; the extension waits for its own save")
check(vm.quote("ann", "vehicle_slot", "rental", nil, r1.orderId).error == "lease_pending"
    and L.getBalance("ann", "survivor").available == afterCharge,
    "manual and automatic renewal of the same cycle cannot both charge")
confirmAll()
local rn = vm.getEntitlement("ann", "vehicle_slot").entitlement
check(rent1(rn).paidUntil == lease0.paidUntil + 7 * DAY and rent1(rn).state == "active" and rn.notice.code == "renewed",
    "a renewal inside grace continues the old period instead of restarting it")

local annB = L.getBalance("ann", "survivor").available
ctx.setNow(rent1(rn).paidUntil + 3 * 7 * DAY)
fire("OnServerStarted")                       -- the server was down for three periods
fire("OnTickEvenPaused")
local charged = annB - L.getBalance("ann", "survivor").available
advance(1000)
fire("OnTickEvenPaused")
local chargedTwice = annB - L.getBalance("ann", "survivor").available
confirmAll()
local dn = vm.getEntitlement("ann", "vehicle_slot").entitlement
check(charged == 250 and chargedTwice == 250 and rent1(dn).paidUntil == ctx.now() + 7 * DAY and rent1(dn).state == "active",
    "after downtime one period is charged, no arrears, and it starts at activation")

local cs = vm.getEntitlement("ann", "vehicle_slot")
local savedOn = proofSnapshot()               -- a save that still has auto-renew on
local cancel = cmd(ann, "entitlement.autoRenew", with({ enabled = false, expectedRevision = cs.entitlement.revision,
    termsRevision = cs.plan.revision, rental = r1.orderId }))
check(cancel.ok and rent1(cancel.snapshot and cancel.snapshot.entitlement).autoRenewState == "pending_off",
    "a cancel stops at once and shows pending until it is saved")
proofRestartFrom(savedOn)                     -- the cancel never reached a save
local replayed = vm.getEntitlement("ann", "vehicle_slot").entitlement
ctx.setNow(rent1(replayed).paidUntil + 1000)
local annC = L.getBalance("ann", "survivor").available
fire("OnTickEvenPaused")
check(rent1(replayed).autoRenew == false and L.getBalance("ann", "survivor").available == annC,
    "a crash cannot revive a cancelled consent: the journaled cancel is replayed and nothing is charged")
local s1 = vm.getEntitlement("ann", "vehicle_slot")
local oldRev = s1.entitlement.revision
vm.setAutoRenew("ann", "vehicle_slot", true, oldRev, s1.plan.revision, r1.orderId)
local staleCancel = vm.setAutoRenew("ann", "vehicle_slot", false, oldRev - 1, s1.plan.revision, r1.orderId)
check(staleCancel.error == "stale_revision" and rent1(vm.getEntitlement("ann", "vehicle_slot").entitlement).autoRenew == true,
    "a cancel naming a revision older than the current consent cannot switch it off")

-- ---------- the source's plan: setPlan / getPlan / setPlanSource, read-only overview ----------
do
    local plans = cmd(boss, "admin.entitlements", { action = "plans" })
    local row = planRowIn(plans.plans)
    check(plans.ok and row ~= nil and row.loaded == true and row.instant == false
        and row.plan.revision == P.row("TestVM", "vehicle_slot").revision and row.lastChange.origin == "defaults"
        and row.source == nil and row.sandboxStatus == nil and row.applies == nil and plans.journal ~= nil,
        "the plans overview lists each product with its plan, last change and source state, and no sandbox status")
    local r0 = row.plan.revision
    local gone = cmd(boss, "admin.entitlements", { action = "apply", sourceMod = "TestVM", productId = "vehicle_slot",
        expectedRevision = r0, values = planValues({ rentalPrice = 300 }), reason = "old editor" })
    local forbidden = cmd(fakePlayer("joe"), "admin.entitlements", { action = "plans", requestId = "plans-joe" })
    check(gone.ok == false and gone.error == "invalid_args" and P.row("TestVM", "vehicle_slot").revision == r0
        and forbidden.error == "forbidden" and forbidden.plans == nil and forbidden.requestId == "plans-joe",
        "the admin plan editor is gone: apply changes nothing, and a refused plans read carries no data")
    local zero = vm.setPlan("vehicle_slot", planValues({ rentalPrice = 0 }))
    local extra = planValues()
    extra.bogus = 1
    local unknownField = vm.setPlan("vehicle_slot", extra)
    local foreign = safe.setPlan("vehicle_slot", planValues({ permanentCurrency = "cat" }))
    local badOrigin = vm.setPlan("vehicle_slot", planValues({ rentalPrice = 300 }), { origin = "sandbox" })
    local longActor = vm.setPlan("vehicle_slot", planValues({ rentalPrice = 300 }), { actor = string.rep("a", 65) })
    check(zero.error == "invalid_plan" and zero.field == "rentalPrice" and unknownField.error == "unknown_fields"
        and unknownField.field == "bogus" and foreign.error == "invalid_plan" and foreign.field == "permanentCurrency"
        and badOrigin.error == "invalid_args" and badOrigin.field == "origin" and longActor.field == "actor"
        and vm.setPlan("nope", planValues()).error == "unknown_product" and P.row("TestVM", "vehicle_slot").revision == r0,
        "setPlan refuses invalid values with the field, a currency the source did not register, bad options and unknown products")
    local auditBefore = (EC.Export.auditEntries(1)[1] or {}).key
    local same = vm.setPlan("vehicle_slot", planValues(), { expectedRevision = r0 - 7 })
    check(same.ok and same.updated == false and same.revision == r0 and #same.changed == 0
        and P.row("TestVM", "vehicle_slot").revision == r0 and (EC.Export.auditEntries(1)[1] or {}).key == auditBefore,
        "the same plan again is a no-op whatever expectedRevision says: no revision, no audit")
    local stale = vm.setPlan("vehicle_slot", planValues({ rentalPrice = 300 }), { expectedRevision = r0 - 1 })
    check(stale.ok == false and stale.error == "stale_revision" and P.row("TestVM", "vehicle_slot").values.rentalPrice ~= 300,
        "a change based on an older revision is refused")
    local qOld = vm.quote("ann", "vehicle_slot", "permanent", 1)
    local set1 = vm.setPlan("vehicle_slot", planValues({ rentalPrice = 300 }), { expectedRevision = r0, origin = "admin",
        actor = "boss", reason = "raise rent\n" .. string.rep("x", 80) })
    local lc = P.row("TestVM", "vehicle_slot").lastChange
    local audit = EC.Export.auditEntries(1)[1] or {}
    local push = lastSent("entitlement.changed")
    local announced = false
    for _, ev in ipairs(eventsOf("entitlement.plan")) do
        if ev.sourceMod == "TestVM" and ev.revision == r0 + 1 and ev.origin == "admin" then announced = true end
    end
    check(set1.ok and set1.updated and set1.revision == r0 + 1 and #set1.changed == 1 and set1.changed[1] == "rentalPrice"
        and lc.actor == "boss" and lc.origin == "admin" and lc.revision == r0 + 1 and #lc.reason == 64
        and string.find(lc.reason, "%c") == nil and audit.action == "entitlement.plan" and audit.field == "rentalPrice"
        and audit.after == 300 and audit.admin == "boss" and audit.origin == "admin" and announced
        and push ~= nil and push.args.productId == "vehicle_slot" and push.args.entitlement == nil,
        "a changed plan is the next revision with who, where and why, an audit per field, an event and the public refresh signal")
    check(rent1(vm.getEntitlement("ann", "vehicle_slot").entitlement).autoRenewState == "paused_terms"
        and vm.purchase("ann", qOld.quote.id).error == "stale_terms",
        "a rent change pauses the consent given for the old rent and makes old quotes stale")
    local longFile = vm.setPlanSource("vehicle_slot", { file = string.rep("f", 161) })
    local noSource = vm.setPlanSource("nope", { file = "x" })
    local okSource = vm.setPlanSource("vehicle_slot", { file = "Lua/TestVM/paid-slots.json",
        problem = { key = "IGUI_Test_FileErr_range", field = "IGUI_Test_Name_rentalPrice", ref = "rent.price\tx" } })
    local gp = vm.getPlan("vehicle_slot")
    gp.source.problem.key = "changed by the caller"
    local overview = planRowIn(cmd(boss, "admin.entitlements", { action = "plans" }).plans) or {}
    local op = (overview.source or {}).problem or {}
    local cleared = vm.setPlanSource("vehicle_slot", { file = "Lua/TestVM/paid-slots.json" })
    check(longFile.error == "invalid_args" and longFile.field == "file"
        and noSource.error == "unknown_product" and okSource.ok and gp.ok and gp.plan.revision == r0 + 1
        and gp.plan.rentalPrice == 300 and gp.lastChange.origin == "admin" and gp.lastChange.revision == r0 + 1
        and gp.source.file == "Lua/TestVM/paid-slots.json" and op.key == "IGUI_Test_FileErr_range"
        and op.field == "IGUI_Test_Name_rentalPrice" and op.ref == "rent.pricex"
        and overview.sourceNameKey == "IGUI_Test_Source" and (overview.sourceName or {}).EN == "Test VM"
        and cleared.ok and vm.getPlan("vehicle_slot").source.problem == nil and vm.getPlan("nope").error == "unknown_product",
        "getPlan and the overview return the plan, its last change, the source's name key and its file problem as a translatable table (a copy); clearing works")
    local function bad(problem) return vm.setPlanSource("vehicle_slot", { problem = problem }).field == "problem" end
    check(bad("rent.price is out of range") and bad({ key = "IGUI bad" }) and bad({ field = "IGUI_Test_Name_rentalPrice" })
        and bad({ key = "IGUI_Test_FileErr_range", field = "rent.price" }) and bad({ key = string.rep("K", 97) })
        and bad({ key = "IGUI_Test_FileErr_range", ref = string.rep("r", 65) }) and bad({ key = "IGUI_Test_FileErr_range", ref = 5 })
        and vm.setPlanSource("vehicle_slot", { problem = { key = "IGUI_Test_FileErr_other", ref = string.rep("r", 64) } }).ok
        and vm.getPlan("vehicle_slot").source.problem.field == nil,
        "a file problem is a translation key, an optional field key and a short raw reference; plain text or malformed keys are refused")
end

-- ---------- refunds ----------
local annR = L.getBalance("ann", "survivor").available
local refundArgs = { action = "refund", username = "ann", sourceMod = "TestVM", productId = "vehicle_slot",
    orderId = p1.orderId, reason = "customer request" }
local rf = cmd(boss, "admin.entitlements", refundArgs)
local rf2 = cmd(boss, "admin.entitlements", { action = "refund", username = "ann", sourceMod = "TestVM",
    productId = "vehicle_slot", orderId = p1.orderId, reason = "customer request" })
check(rf.ok and rf2.ok and rf2.duplicate == true and L.getBalance("ann", "survivor").available == annR + 1000
    and E.peek("TestVM", "ann", "vehicle_slot").perm == 1,
    "an admin refund reverses the original order once and takes its unit back in the same commit")
local today = nil
for _, s in ipairs(G.sources()) do if s.modId == "TestVM" then today = s.today end end
check(today ~= nil and today.refund == 1000 and today.mint == 0 and S.modData().config.sources.TestVM.dailyMintCap == 0,
    "a refund needs no mint headroom and is counted apart from mint")
local notLatest = vm.refund("ann", "vehicle_slot", r1.orderId, { reason = "old period" })
check(notLatest.ok == false and notLatest.error == "refund_not_latest",
    "a rental period that a later one depends on cannot be refunded")
local lastOrder = rent1(E.peek("TestVM", "ann", "vehicle_slot")).lease.last
local latest = vm.refund("ann", "vehicle_slot", lastOrder, { reason = "latest period" })
local afterRefund = rent1(E.peek("TestVM", "ann", "vehicle_slot"))
check(latest.ok and afterRefund.auto.on == false and afterRefund.lease.last ~= lastOrder,
    "refunding the latest period restores the previous lease and switches auto-renew off in the same commit")

-- ---------- the player's own list (the wallet's slots tab) and what a player's snapshot omits ----------
do
    local function owned(name)                 -- "<source>/<product>" of every row this login holds
        local set = {}
        for m, byUser in pairs(S.modData().entitlements.rows) do
            for p in pairs(byUser[name] or {}) do set[m .. "/" .. p] = true end
        end
        return set
    end
    local function listed(res)
        local set, n = {}, 0
        for _, env in ipairs(res.entries or {}) do set[env.sourceMod .. "/" .. env.productId], n = env, n + 1 end
        return set, n
    end
    local function sameKeys(a, b)
        for k in pairs(a) do if not b[k] then return false end end
        for k in pairs(b) do if not a[k] then return false end end
        return true
    end
    local function orderIn(env, id)
        for _, o in ipairs(env and env.orders or {}) do if o.orderId == id then return o end end
        return nil
    end
    local mine = cmd(ann, "entitlement.list", { requestId = "list-ann" })
    local theirs = cmd(bob, "entitlement.list", {})
    local annSet = listed(mine)
    local bobSet = listed(theirs)
    local annSlot, bobSlot = annSet["TestVM/vehicle_slot"] or {}, bobSet["TestVM/vehicle_slot"] or {}
    check(mine.ok and mine.requestId == "list-ann" and mine.more == nil and sameKeys(annSet, owned("ann"))
        and sameKeys(bobSet, owned("bob")) and annSlot.sourceNameKey == "IGUI_Test_Source"
        and (annSlot.sourceName or {}).EN == "Test VM" and annSlot.nameKey == "IGUI_Test_Slot"
        and (annSlot.entitlement or {}).revision == E.peek("TestVM", "ann", "vehicle_slot").rev
        and (bobSlot.entitlement or {}).revision == E.peek("TestVM", "bob", "vehicle_slot").rev
        and orderIn(annSlot, p1.orderId) ~= nil and orderIn(bobSlot, p1.orderId) == nil,
        "entitlement.list answers every product of the caller's own login, with the source's name, and nobody else's")
    local st = cmd(ann, "entitlement.state", with({}))
    local stored = nil
    for _, o in ipairs(E.peek("TestVM", "ann", "vehicle_slot").orders) do if o.id == p1.orderId then stored = o end end
    local listedRefund = (orderIn(annSlot, p1.orderId) or {}).refund or {}
    local stateRefund = (orderIn(st, p1.orderId) or {}).refund or {}
    local desk = cmd(boss, "admin.entitlements", { action = "orders", username = "ann" })
    local deskRefund = nil
    for _, o in ipairs(desk.orders or {}) do if o.orderId == p1.orderId then deskRefund = o.refund end end
    check(stored ~= nil and stored.rf.by == "boss" and listedRefund.amount == 1000 and listedRefund.txId ~= nil
        and listedRefund.by == nil and stateRefund.amount == 1000 and stateRefund.by == nil
        and deskRefund ~= nil and deskRefund.amount == 1000 and deskRefund.txId == listedRefund.txId,
        "a player's snapshot carries the refund's amount, time and transaction but never the admin who made it; the desk's rows are unchanged")
    local keep = E.LIST_MAX
    E.LIST_MAX = 0
    local cut = cmd(ann, "entitlement.list", {})
    E.LIST_MAX = keep
    check(cut.ok and #cut.entries == 0 and cut.more == true, "a list past E.LIST_MAX is cut and says so")
    -- a second copy of the module before its ModData is ready: the command answers not_ready
    local fakeS = setmetatable({ handlers = {}, onInit = function() end }, { __index = S })
    local env = setmetatable({ Events = { OnTickEvenPaused = { Add = function() end } },
        MinidoracatEconomy = setmetatable({ Server = fakeS, Entitlements = false, v1 = false,
            Integration = setmetatable({}, { __index = G }), EntitlementPlans = setmetatable({}, { __index = P }) },
            { __index = EC }) }, { __index = _G })
    local chunk = loadfile(ctx.media .. "/server/MinidoracatEconomy/ECEntitlements.lua", "t", env)
    chunk()
    fakeS.handlers["entitlement.list"](ann, { requestId = "list-early" })
    local early = (lastSent("entitlement.list") or {}).args or {}
    check(early.ok == false and early.error == "not_ready" and early.entries == nil and early.requestId == "list-early",
        "before ModData is ready the list answers not_ready and carries nothing")
end

-- ---------- receipts name the entitlement reason and the product ----------
do
    local ring = cmd(ann, "wallet.state", {}).receipts or {}
    local refundLine = ring[#ring] or {}
    local purchase = nil
    advance(1000)
    fire("OnTickEvenPaused")                   -- the export queue writes the receipt files
    for _, f in pairs(ctx.files()) do
        for _, line in ipairs(f.lines or {}) do
            if string.find(line, '"entitlement_purchase"', 1, true) then
                local rec = EC.jsonDecode(line)
                if type(rec) == "table" and rec.delta ~= nil and rec.type == "mod" then purchase = purchase or rec end
            end
        end
    end
    check(refundLine.reasonCode == "entitlement_refund" and refundLine.nameKey == "IGUI_Test_Slot"
        and refundLine.sourceMod == "TestVM" and purchase ~= nil and purchase.nameKey == "IGUI_Test_Slot"
        and purchase.sourceMod == "TestVM",
        "the receipt ring and the receipt file carry the entitlement reason code and the product's name key")
    local spoof = vm.post({ requestId = "ent-spoof-1", reasonCode = "entitlement_purchase", nameKey = "IGUI_Spoof",
        postings = { { account = "ann", currency = "survivor", amount = -1 },
            { account = G.account("TestVM"), currency = "survivor", amount = 1 } } })
    local last = L.receipts("ann")
    last = last[#last] or {}
    check(spoof.ok and last.reasonCode == "entitlement_purchase" and last.nameKey == nil,
        "a source posting through the facade cannot put a product name on the receipt")
end

-- ---------- the list stays inside one reply at its cap, whatever a source names itself ----------
-- Like SD-12: one real envelope grown to the longest it can be (E.ORDERS_KEEP orders and
-- E.RENTALS_MAX rentals, the biggest of each this world holds, keys at their maximum) times
-- E.LIST_MAX, from a source whose display name lists hundreds of languages.
do
    local names = { CH = string.rep("c", G.NAME_MAX), EN = string.rep("e", G.NAME_MAX) }
    for i = 1, 600 do names[string.format("L%07d", i)] = string.rep("x", G.NAME_MAX) end
    local wide = V.registerSource({ modId = "TestWide", currencies = { "survivor" }, reasonCodes = REASONS,
        nameKey = string.rep("S", G.NAME_KEY_MAX), displayName = names })
    local reg = wide.registerProduct({ id = "wide_slot", nameKey = string.rep("N", P.NAME_KEY_MAX),
        defaults = defaults(), instant = true })
    local wd = fakePlayer("wd1")
    ctx.setOnline({ ann, bob, boss, wd })
    L.credit("wd1", "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-wide-wd1", reasonCode = "t" })
    local paid = wide.purchase("wd1", wide.quote("wd1", "wide_slot", "permanent", 1).quote.id)
    local res = cmd(wd, "entitlement.list", {})
    local annList = cmd(ann, "entitlement.list", {})
    ctx.setOnline({ ann, bob, boss })
    local env = (res.entries or {})[1] or {}
    local function biggest(list)
        local best, size = nil, -1
        for _, v in ipairs(list or {}) do
            local n = S.wireBytes(v)
            if n > size then best, size = v, n end
        end
        return best
    end
    local allOrders, allRentals = {}, {}
    for _, e in ipairs({ env, (annList.entries or {})[1] or {} }) do
        for _, o in ipairs(e.orders or {}) do allOrders[#allOrders + 1] = o end
        for _, r in ipairs((e.entitlement or {}).rentals or {}) do allRentals[#allRentals + 1] = r end
    end
    local order, rental = biggest(allOrders), biggest(allRentals)
    local filled = order ~= nil and rental ~= nil and order.refund ~= nil and rental.terms ~= nil
    if filled then
        rental.autoTerms = rental.autoTerms or { price = rental.terms.price, currency = rental.terms.currency,
            days = rental.terms.days }
        env.orders, env.entitlement.rentals = {}, {}
        for i = 1, E.ORDERS_KEEP do env.orders[i] = order end
        for i = 1, E.RENTALS_MAX do env.entitlement.rentals[i] = rental end
    end
    local per = S.wireBytes(env)
    local rest = S.wireBytes({ ok = true, entries = {}, more = true, requestId = string.rep("r", G.REQUEST_ID_MAX) })
    local kept = 0
    for _ in pairs(G.source("TestWide").displayName) do kept = kept + 1 end
    local sent = 0
    for _ in pairs(env.sourceName or {}) do sent = sent + 1 end
    check(reg.ok and paid.ok and filled and sent == 2 and env.sourceName.CH == names.CH and env.sourceName.EN == names.EN
        and kept == 602 and per * E.LIST_MAX + rest < S.REPLY_MAX_BYTES * 0.8,
        "a list at E.LIST_MAX with every product at its longest fits one reply with room to spare, and a source's"
            .. " display name goes out as the two languages the client reads (" .. per .. " bytes a product)")
end

-- ---------- long life, privacy, admin view, budget, LRU ----------
for _ = 1, 21 do
    advance(1000)
    fire("OnServerStarted")
end
check(vm.getEntitlement("ann", "vehicle_slot").entitlement.permanent == 1 and #S.modData().meta.history == 20,
    "twenty-one restarts later the permanent unit is still usable: it carries no epoch stamp")
local spy = cmd(bob, "entitlement.order", with({ orderId = p1.orderId }))
check(spy.ok and spy.known == false and spy.snapshot.entitlement.permanent == 0,
    "another player's order is never found in one's own row")
local account = cmd(boss, "admin.entitlements", { action = "account", username = "ann" })
check(account.ok and #account.entries == 1 and account.entries[1].sourceMod == "TestVM" and account.perms.write == true,
    "the admin account view lists the player's entitlements per source")
local qb = vm.quote("ann", "vehicle_slot", "permanent", 1)
for _ = 1, G.CALLS_PER_TICK do G.takeCall("TestVM") end
local limited = vm.purchase("ann", qb.quote.id)
fire("OnTickEvenPaused")
local paid = vm.purchase("ann", qb.quote.id)
check(limited.error == "rate_limited" and paid.ok == true, "entitlement money shares the source's per-tick budget")
for i = 1, L.IDEMPOTENCY_MAX + 1 do
    L.credit("lru-filler", "survivor", 1, "SYSTEM_MINT", { requestId = "ent-lru-" .. i, reasonCode = "t" })
end
local annL = L.getBalance("ann", "survivor").available
local lruAgain = vm.purchase("ann", paid.orderId)
check(lruAgain.ok and lruAgain.duplicate == true and L.getBalance("ann", "survivor").available == annL,
    "after the ledger's idempotency window rotated, a resend is answered from the order ring and charges nothing")

-- ---------- review fixes (2026-09-27): one counterexample per finding ----------
-- Each finding in its own do-block: this chunk is close to Lua's 200 active locals.
local function renter(name, funds)             -- a confirmed active lease under a saved consent
    L.credit(name, "survivor", funds, "SYSTEM_MINT", { requestId = "ent-fix-" .. name, reasonCode = "t" })
    vm.purchase(name, vm.quote(name, "vehicle_slot", "rental").quote.id)
    confirmAll()                               -- the payment is saved: the period starts, journaled
    confirmAll()                               -- the activation is saved
    local s = vm.getEntitlement(name, "vehicle_slot")
    vm.setAutoRenew(name, "vehicle_slot", true, s.entitlement.revision, s.plan.revision, rent1(s.entitlement).id)
    confirmAll()                               -- the consent is saved
    return vm.getEntitlement(name, "vehicle_slot")
end
local function offLinesOf(name, kind)
    local n = 0
    for _, line in ipairs((ctx.files()[E.JOURNAL_FILE] or { lines = {} }).lines) do
        local rec = EC.jsonDecode(line)
        if type(rec) == "table" and rec.k == (kind or "off") and rec.acct == name then n = n + 1 end
    end
    return n
end
local rentPrice = P.row("TestVM", "vehicle_slot").values.rentalPrice

-- 1. a cancel whose off line cannot be written is not done; the line is owed and written once it can
do
    local cf = renter("cf1", 2000)
    local savedOnCf = proofSnapshot()          -- a save with the consent still on
    ctx.writerDeny()[E.JOURNAL_FILE] = true
    local cfId = rent1(cf.entitlement).id
    local cfail = vm.setAutoRenew("cf1", "vehicle_slot", false, cf.entitlement.revision, cf.plan.revision, cfId)
    local cfailAgain = vm.setAutoRenew("cf1", "vehicle_slot", false, cf.entitlement.revision + 1, cf.plan.revision, cfId)
    local cfe = cfail.snapshot and cfail.snapshot.entitlement or {}
    check(cfail.ok == false and cfail.error == "journal_unavailable" and rent1(cfe).autoRenew == false
        and rent1(cfe).autoRenewState == "pending_off" and cfe.wait ~= nil and cfe.wait.code == "journal_blocked"
        and cfailAgain.error == "journal_unavailable" and cfailAgain.duplicate == nil,
        "a cancel whose off line cannot be written stops here but is not reported done, and resending it is no duplicate")
    ctx.writerDeny()[E.JOURNAL_FILE] = nil
    advance(61000)
    fire("OnTickEvenPaused")                   -- the journal works again: the owed line is written by itself
    local cfLines = offLinesOf("cf1")
    local cfResent = vm.setAutoRenew("cf1", "vehicle_slot", false, 0, cf.plan.revision, cfId)
    proofRestartFrom(savedOnCf)                -- the cancel never reached a save
    ctx.setNow(rent1(E.peek("TestVM", "cf1", "vehicle_slot")).lease.paidUntil + 1000)
    local cfBal = L.getBalance("cf1", "survivor").available
    fire("OnTickEvenPaused")
    check(cfLines == 1 and cfResent.ok and cfResent.duplicate == true and rent1(E.peek("TestVM", "cf1", "vehicle_slot")).auto.on == false
        and L.getBalance("cf1", "survivor").available == cfBal,
        "the owed off line lands once the journal works; a crash back to the consent replays it and charges nothing")
end

-- 9. emptying the journal: a writer that does not open keeps every line and says so, retried slowly
do
    L.credit("tj1", "survivor", rentPrice, "SYSTEM_MINT", { requestId = "ent-fix-tj1", reasonCode = "t" })
    vm.purchase("tj1", vm.quote("tj1", "vehicle_slot", "rental").quote.id)
    confirmAll()                               -- the activation is journaled
    ctx.writerDeny()[E.JOURNAL_FILE] = true
    confirmAll()                               -- the activation is saved: no line is needed any more
    local keptLines = #ctx.files()[E.JOURNAL_FILE].lines
    advance(1000)
    fire("OnTickEvenPaused")
    local jsDenied = E.journalStatus()
    ctx.writerDeny()[E.JOURNAL_FILE] = nil
    check(keptLines > 0 and jsDenied.state == "write_failed" and jsDenied.needSeq > 0
        and #ctx.files()[E.JOURNAL_FILE].lines == keptLines,
        "a journal that cannot be emptied keeps its lines and reports write_failed instead of claiming it is healthy")
    advance(61000)
    fire("OnTickEvenPaused")
    local jsBack = E.journalStatus()
    check(#ctx.files()[E.JOURNAL_FILE].lines == 0 and jsBack.state == "ok" and jsBack.needSeq == 0,
        "once it can be written the journal is emptied, and only an empty read-back clears what it needed")
end

-- 1b. an off line that landed but could not be read back is kept, never emptied as unneeded
do
    local c2 = renter("cf2", 2000)
    local realReader, failReads = getFileReader, 1
    getFileReader = function(path, create)
        if path == E.JOURNAL_FILE and failReads > 0 then
            failReads = failReads - 1
            error("java.io.IOException: read back")
        end
        return realReader(path, create)
    end
    local c2off = vm.setAutoRenew("cf2", "vehicle_slot", false, c2.entitlement.revision, c2.plan.revision, rent1(c2.entitlement).id)
    getFileReader = realReader
    advance(61000)
    fire("OnTickEvenPaused")                   -- the journal is read again
    local c2Lines = offLinesOf("cf2")
    local c2again = vm.setAutoRenew("cf2", "vehicle_slot", false, 0, c2.plan.revision, rent1(c2.entitlement).id)
    check(c2off.error == "journal_unavailable" and c2Lines == 1 and c2again.ok and c2again.duplicate == true,
        "an off line that landed but could not be read back is found on the next read and kept")
end

-- 1c. a journal that grew past its limit is full, which is not the same as unreadable, and is not read to its end
do
    local kept, realReader, read = ctx.files()[E.JOURNAL_FILE], getFileReader, 0
    local rows = {}
    for i = 1, E.JOURNAL_MAX_LINES + 500 do rows[i] = "" end
    ctx.files()[E.JOURNAL_FILE] = { lines = rows, opens = 0 }
    getFileReader = function(path, create)
        local reader = realReader(path, create)
        if path ~= E.JOURNAL_FILE or not reader then return reader end
        return { readLine = function() read = read + 1; return reader:readLine() end, close = function() end }
    end
    local world = proofSnapshot()
    proofRestartFrom(world)
    local state = E.journalStatus().state
    getFileReader = realReader
    ctx.files()[E.JOURNAL_FILE] = kept
    proofRestartFrom(world)
    check(state == "full" and read == E.JOURNAL_MAX_LINES + 1 and E.journalStatus().state == "ok",
        "a journal past its limit is reported full after one row too many, and works again once it is short enough")
end

-- 7. a consent that lapses for want of money is journaled like a cancel
do
    renter("lp1", rentPrice)
    local lpSaved = proofSnapshot()            -- the consent is on in this save
    local lpLease = rent1(E.peek("TestVM", "lp1", "vehicle_slot")).lease
    ctx.setNow(lpLease.paidUntil + lpLease.G + 1000)
    fire("OnTickEvenPaused")                   -- due, no money, grace over: the consent lapses
    local lapsed = vm.getEntitlement("lp1", "vehicle_slot").entitlement
    proofRestartFrom(lpSaved)                  -- crash: the save still has the consent on
    L.credit("lp1", "survivor", 1000, "SYSTEM_MINT", { requestId = "ent-fix-lp1-topup", reasonCode = "t" })
    local lpBal = L.getBalance("lp1", "survivor").available
    advance(1000)
    fire("OnTickEvenPaused")
    check(rent1(lapsed).autoRenew == false and lapsed.notice ~= nil and lapsed.notice.code == "renewal_failed" and offLinesOf("lp1") == 1
        and rent1(E.peek("TestVM", "lp1", "vehicle_slot")).auto.on == false and L.getBalance("lp1", "survivor").available == lpBal,
        "a consent that lapsed for want of money is journaled: a crash back to it charges nothing after a top-up")
end

-- 2. a renewal reads the row, the consent and the plan again after the consumer's callback
do
    renter("rn1", 2000)
    ctx.setNow(rent1(E.peek("TestVM", "rn1", "vehicle_slot")).lease.paidUntil + 1000)
    gate.reenter = function()                  -- the consumer cancels and consents again meanwhile
        local s = vm.getEntitlement("rn1", "vehicle_slot")
        gate.cancelled = vm.setAutoRenew("rn1", "vehicle_slot", false, s.entitlement.revision, s.plan.revision, rent1(s.entitlement).id)
        s = vm.getEntitlement("rn1", "vehicle_slot")
        gate.consented = vm.setAutoRenew("rn1", "vehicle_slot", true, s.entitlement.revision, s.plan.revision, rent1(s.entitlement).id)
    end
    local rnBal = L.getBalance("rn1", "survivor").available
    fire("OnTickEvenPaused")
    gate.reenter = nil
    local rnE = vm.getEntitlement("rn1", "vehicle_slot").entitlement
    check(gate.cancelled ~= nil and gate.cancelled.ok and gate.consented ~= nil and gate.consented.ok
        and rent1(rnE).autoRenewState == "pending_on" and rent1(rnE).pendingOrderId == nil and L.getBalance("rn1", "survivor").available == rnBal,
        "a gate that cancels and consents again during a renewal: the new, unsaved consent is never charged")
end

-- 4. a new consent passes the payment gate; a cancel passes regardless
do
    advance(61000)                             -- past the consent cooldown
    local function consentNow(on)
        local s = vm.getEntitlement("rn1", "vehicle_slot")
        return vm.setAutoRenew("rn1", "vehicle_slot", on, s.entitlement.revision, s.plan.revision, rent1(s.entitlement).id)
    end
    consentNow(false)
    S.modData().frozen.rn1 = { admin = "boss" }
    local frozenOn = consentNow(true)
    S.modData().frozen.rn1 = nil
    local cfgCur = S.modData().config.currencies
    cfgCur.survivor = cfgCur.survivor or {}
    cfgCur.survivor.enabled = false
    local disabledOn = consentNow(true)
    cfgCur.survivor.enabled = nil
    local fineOn = consentNow(true)
    S.modData().frozen.rn1 = { admin = "boss" }
    local frozenOff = consentNow(false)
    S.modData().frozen.rn1 = nil
    check(frozenOn.error == "account_frozen" and disabledOn.error == "currency_disabled" and fineOn.ok and frozenOff.ok
        and rent1(E.peek("TestVM", "rn1", "vehicle_slot")).auto.on == false,
        "a frozen account or a disabled currency cannot consent to auto-renew; a cancel goes through regardless")
end

-- 3. only the row a quote was issued for can prove it unpaid
do
    L.credit("go1", "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-fix-go1", reasonCode = "t" })
    local paidA = vm.purchase("go1", vm.quote("go1", "vehicle_slot", "permanent", 1).quote.id)
    local openA = vm.quote("go1", "vehicle_slot", "permanent", 1)
    advance(121000)
    fire("OnTickEvenPaused")                   -- the quote expires unpaid
    local ownA = vm.getOrder("go1", "vehicle_slot", openA.quote.id)
    local crossPaid = safe.getOrder("go1", "vehicle_slot", paidA.orderId)
    local crossOpen = safe.getOrder("go1", "vehicle_slot", openA.quote.id)
    local otherUser = vm.getOrder("bob", "vehicle_slot", openA.quote.id)
    check(paidA.ok and ownA.known == true and ownA.order.status == "unsubmitted" and crossPaid.known == false
        and crossOpen.known == false and otherUser.known == false,
        "only the source/account/product a quote was issued for proves it unpaid; another source or player reads unknown")
    local firstQuote = vm.quote("go1", "vehicle_slot", "permanent", 1)
    for _ = 1, E.CLOSED_KEEP do vm.quote("go1", "vehicle_slot", "permanent", 1) end
    local inRing = vm.getOrder("go1", "vehicle_slot", firstQuote.quote.id)
    vm.quote("go1", "vehicle_slot", "permanent", 1)
    local pastRing = vm.getOrder("go1", "vehicle_slot", firstQuote.quote.id)
    check(inRing.known == true and inRing.order.status == "unsubmitted" and pastRing.known == false,
        "the unpaid proofs are a bounded ring: past it an old quote reads unknown, never unpaid")
end

-- 8. a plan an older version saved that no longer validates is provisional until setPlan replaces it
do
    S.modData().entitlements.plans.TestVM.bad_plan = { revision = 4, values = defaults({ permanentPrice = 0 }),
        nameKey = "K", applies = { { requestId = "old-apply" } } }
    local badReg = vm.registerProduct({ id = "bad_plan", nameKey = "K", defaults = defaults() })
    local badRow = P.row("TestVM", "bad_plan")
    local badSnap = vm.getEntitlement("go1", "bad_plan")
    check(badReg.ok and badRow.provisional == true and badRow.revision == 4 and badRow.applies == nil
        and badSnap.plan.provisional == true and badSnap.available == false
        and vm.quote("go1", "bad_plan", "permanent", 1).error == "product_unavailable",
        "an old plan that no longer validates is provisional and sells nothing; its old apply receipts are dropped")
    local fixed = vm.setPlan("bad_plan", defaults(), { expectedRevision = 4 })
    check(fixed.ok and fixed.updated == true and fixed.revision == 5 and P.row("TestVM", "bad_plan").provisional == nil
        and vm.getEntitlement("go1", "bad_plan").available == true,
        "setPlan replaces a provisional plan, even with the very values it shows")
end

-- 5. an entitlement refund uses the one admin reason rule
do
    local paid = E.peek("TestVM", "go1", "vehicle_slot").orders[1]
    local blankReason = cmd(boss, "admin.entitlements", { action = "refund", username = "go1", sourceMod = "TestVM",
        productId = "vehicle_slot", orderId = paid.id, reason = string.rep("\227\128\128", 3) })
    local longReason = cmd(boss, "admin.entitlements", { action = "refund", username = "go1", sourceMod = "TestVM",
        productId = "vehicle_slot", orderId = paid.id, reason = string.rep("a", EC.Admin.REASON_MAX + 1) })
    check(blankReason.error == "reason_blank" and longReason.error == "reason_too_long"
        and E.peek("TestVM", "go1", "vehicle_slot").orders[1].st == "paid",
        "an entitlement refund shares the admin reason rule: ideographic blanks and 1001 characters are refused")
end

-- 10. independent rentals (2026-10-04): every rental is a contract with its own units, period,
-- recorded terms, renewal, consent and refund; together they stay within the plan's rental limit.
-- The blocks share their state through `mx` (this chunk is close to Lua's 200 active locals).
local mx = {}
do
    local planNow = P.row("TestVM", "vehicle_slot").values
    mx.price, mx.period = planNow.rentalPrice, planNow.rentalDays * DAY
    L.credit("mx1", "survivor", 30 * mx.price, "SYSTEM_MINT", { requestId = "ent-fix-mx1", reasonCode = "t" })
    mx.ent = function() return vm.getEntitlement("mx1", "vehicle_slot").entitlement end
    mx.buy = function(qty, rental)
        local q = vm.quote("mx1", "vehicle_slot", "rental", qty, rental)
        if not q.ok then return q end
        return vm.purchase("mx1", q.quote.id)
    end
    local a = mx.buy(2)
    confirmAll()                               -- the payment is saved: this rental starts now
    local tA = ctx.now()
    confirmAll()
    advance(DAY)
    local b = mx.buy(1)
    local overPending = vm.quote("mx1", "vehicle_slot", "rental", 1)
    confirmAll()
    local tB = ctx.now()
    confirmAll()
    local s = mx.ent()
    mx.a, mx.ra, mx.rb = a, s.rentals[1] or {}, s.rentals[2] or {}
    check(a.ok and b.ok and #s.rentals == 2 and mx.ra.id == a.orderId and mx.rb.id == b.orderId
        and mx.ra.quantity == 2 and mx.rb.quantity == 1 and mx.ra.paidUntil == tA + mx.period
        and mx.rb.paidUntil == tB + mx.period and s.rental == 3 and s.usable == 3 and s.rentalCommitted == 3
        and (mx.ra.terms or {}).price == mx.price and (mx.ra.terms or {}).amount == 2 * mx.price
        and overPending.error == "limit_reached",
        "rentals stand side by side, each from its own activation and with its own terms; one still being paid counts toward the limit")
end
do
    local renewB = mx.buy(nil, mx.rb.id)
    confirmAll()
    confirmAll()
    local s = mx.ent()
    check(renewB.ok and (s.rentals[1] or {}).paidUntil == mx.ra.paidUntil
        and (s.rentals[2] or {}).paidUntil == mx.rb.paidUntil + mx.period
        and vm.quote("mx1", "vehicle_slot", "rental", 2, mx.rb.id).error == "invalid_args"
        and vm.quote("mx1", "vehicle_slot", "rental", nil, "no-such-rental").error == "rental_unknown",
        "a renewal extends only the rental it names and keeps its units; an unknown rental is refused")
end
do
    local sc = vm.getEntitlement("mx1", "vehicle_slot")
    local noRental = vm.setAutoRenew("mx1", "vehicle_slot", true, sc.entitlement.revision, sc.plan.revision)
    local onA = vm.setAutoRenew("mx1", "vehicle_slot", true, sc.entitlement.revision, sc.plan.revision, mx.ra.id)
    confirmAll()                               -- the consent is saved
    mx.onA = noRental.error == "invalid_args" and onA.ok
    local function applyPlan(over)
        return vm.setPlan("vehicle_slot", planValues(over), { expectedRevision = P.row("TestVM", "vehicle_slot").revision,
            origin = "admin", actor = "boss", reason = "contract terms" })
    end
    local function stateA() return (mx.ent().rentals[1] or {}).autoRenewState end
    local other = applyPlan({ permanentPrice = P.row("TestVM", "vehicle_slot").values.permanentPrice + 1 })
    local afterOther = stateA()
    local rent = applyPlan({ rentalPrice = mx.price + 5 })
    local afterRent = stateA()
    local back = applyPlan({ rentalPrice = mx.price })
    check(other.ok and rent.ok and back.ok and afterOther == "on" and afterRent == "paused_terms" and stateA() == "on",
        "a consent keeps the terms it was given for: another plan edit leaves it on, a rent change pauses it, the agreed rent back resumes it")
end
do
    local bal = L.getBalance("mx1", "survivor").available
    ctx.setNow(mx.ra.paidUntil + 1000)
    fire("OnTickEvenPaused")                   -- only rental A is due
    local s = mx.ent()
    local ra, rb = s.rentals[1] or {}, s.rentals[2] or {}
    check(mx.onA and bal - L.getBalance("mx1", "survivor").available == 2 * mx.price
        and ra.autoPending == true and ra.pendingOrderId ~= nil and s.pendingOrderId == nil and s.rental == 3
        and (ra.autoTerms or {}).price == mx.price and rb.autoRenewState == "off" and rb.pendingOrderId == nil,
        "a consent belongs to one rental: only it is charged when due, its units times the agreed rent, and a renewal the server started is not the player's pending purchase")
end
do
    confirmAll()                               -- A's renewal is saved and starts
    confirmAll()
    local s4 = vm.getEntitlement("mx1", "vehicle_slot")
    local onB = vm.setAutoRenew("mx1", "vehicle_slot", true, s4.entitlement.revision, s4.plan.revision, mx.rb.id)
    confirmAll()
    local bothOn = proofSnapshot()             -- a save with both consents on
    local s5 = vm.getEntitlement("mx1", "vehicle_slot")
    local offA = vm.setAutoRenew("mx1", "vehicle_slot", false, s5.entitlement.revision, s5.plan.revision, mx.ra.id)
    proofRestartFrom(bothOn)                   -- the cancel of A never reached a save
    local s = mx.ent()
    check((s4.entitlement.rentals[1] or {}).paidUntil == mx.ra.paidUntil + mx.period and onB.ok and offA.ok
        and (s.rentals[1] or {}).autoRenew == false and (s.rentals[2] or {}).autoRenew == true,
        "a journaled cancel is replayed onto its own rental only: the other rental's consent survives the crash")
end
do
    local s7 = vm.getEntitlement("mx1", "vehicle_slot")
    vm.setAutoRenew("mx1", "vehicle_slot", false, s7.entitlement.revision, s7.plan.revision, mx.rb.id)
    confirmAll()                               -- both cancels are saved
    ctx.setNow((s7.entitlement.rentals[1] or {}).graceUntil + 1000)
    fire("OnTickEvenPaused")
    local s = mx.ent()
    check(#s.rentals == 1 and (s.rentals[1] or {}).id == mx.rb.id and s.rental == 1 and s.usable == 1
        and s.rentalCommitted == 1,
        "a rental past its grace with no consent left leaves the list; only its own units stop counting")
end
do
    local cap = E.RENTALS_MAX
    E.RENTALS_MAX = 1
    local capped = vm.quote("mx1", "vehicle_slot", "rental", 1)
    E.RENTALS_MAX = cap
    local lastA = nil
    for _, o in ipairs(E.peek("TestVM", "mx1", "vehicle_slot").orders) do
        if lastA == nil and o.rental == mx.ra.id then lastA = o.id end
    end
    local bal = L.getBalance("mx1", "survivor").available
    local firstA = vm.refund("mx1", "vehicle_slot", mx.a.orderId, { reason = "old period" })
    local endedA = vm.refund("mx1", "vehicle_slot", lastA, { reason = "ended rental" })
    local c = mx.buy(1)
    local cancelC = vm.refund("mx1", "vehicle_slot", c.orderId, { reason = "never started" })
    local s = mx.ent()
    check(capped.error == "rental_count_limit" and firstA.error == "refund_not_latest" and endedA.ok and cancelC.ok
        and #s.rentals == 1 and (s.rentals[1] or {}).id == mx.rb.id
        and L.getBalance("mx1", "survivor").available == bal + 2 * mx.price,
        "refunds: an ended rental returns its newest order's money only, an older period is refused, and a rental still being paid goes with its money")
end
do
    local d = mx.buy(2)
    confirmAll()
    confirmAll()
    local applied = vm.setPlan("vehicle_slot", planValues({ rentalLimit = 2 }),
        { expectedRevision = P.row("TestVM", "vehicle_slot").revision, reason = "fewer rentals" })
    local s = mx.ent()
    local dv = s.rentals[2] or {}
    mx.d = dv.id
    check(d.ok and applied.ok and s.rentalCommitted == 3 and dv.state == "paused_terms"
        and vm.quote("mx1", "vehicle_slot", "rental", 1).error == "limit_reached"
        and vm.quote("mx1", "vehicle_slot", "rental", nil, dv.id).error == "limit_reached",
        "below a lowered rental limit an account keeps its rentals running but buys no new rental and renews none")
end
do
    local sb = vm.getEntitlement("mx1", "vehicle_slot")
    local onB = vm.setAutoRenew("mx1", "vehicle_slot", true, sb.entitlement.revision, sb.plan.revision, mx.rb.id)
    confirmAll()                               -- the consent is saved; B is due but over the limit
    local bal = L.getBalance("mx1", "survivor").available
    local lease = E.peek("TestVM", "mx1", "vehicle_slot").rentals[1].lease
    ctx.setNow(lease.paidUntil + lease.G + HOUR)
    fire("OnTickEvenPaused")                   -- grace over, still over the limit: the consent lapses
    local lapsed = mx.ent()
    confirmAll()                               -- the lapse is saved: the ended rental leaves
    local s = mx.ent()
    check(onB.ok and (lapsed.rentals[1] or {}).autoRenew == false and lapsed.notice ~= nil
        and lapsed.notice.error == "limit_reached" and lapsed.notice.rental == mx.rb.id
        and L.getBalance("mx1", "survivor").available == bal and #s.rentals == 1 and (s.rentals[1] or {}).id == mx.d
        and s.rentalCommitted == 2 and vm.quote("mx1", "vehicle_slot", "rental", nil, mx.d).ok == true,
        "over the limit a due rental is never charged: at the end of its grace its consent lapses and it ends, and the rest renew again")
end

-- 10b. several periods in one order (API rev 7, quote `periods`): one payment and one order whose
-- lease runs that many periods; a refund takes the whole order back; auto-renew stays one period.
-- A one-day product (like a daily insurance). Shared state in `pk` (locals budget, see above).
local pk = {}
do
    local reg = vm.registerProduct({ id = "multi_slot", nameKey = "K", defaults = defaults({ rentalDays = 1,
        graceHours = 1, reminderHours = 0, rentalLimit = 1 }) })
    L.credit("pk1", "survivor", 40 * DEFAULTS.rentalPrice, "SYSTEM_MINT", { requestId = "ent-fix-pk1", reasonCode = "t" })
    fire("OnTickEvenPaused")
    pk.price = DEFAULTS.rentalPrice
    pk.bal = function() return L.getBalance("pk1", "survivor").available end
    pk.ent = function() return vm.getEntitlement("pk1", "multi_slot").entitlement end
    pk.quote = function(rental, periods) return vm.quote("pk1", "multi_slot", "rental", nil, rental, periods) end
    local refused = true
    for _, k in ipairs({ 0, E.RENTAL_PERIODS_MAX + 1, 1.5, "3" }) do
        if pk.quote(nil, k).error ~= "invalid_args" then refused = false end
    end
    local perm = vm.quote("pk1", "multi_slot", "permanent", 1, nil, 2)
    local one = pk.quote(nil, nil)
    check(reg.ok and refused and perm.error == "invalid_args" and one.ok and one.quote.periods == 1
        and one.quote.amount == pk.price and V.API_REVISION >= 7 and V.CAPABILITIES.rentalPeriods == true
        and V.RENTAL_PERIODS_MAX == 365 and E.RENTAL_PERIODS_MAX == 365,
        "rev 7 periods: 0, 366, a fraction, a string and periods on a permanent quote are invalid_args; none is one period at the one-period price")
end
do
    fire("OnTickEvenPaused")
    local before = pk.bal()
    local q = pk.quote(nil, 3)
    local p = vm.purchase("pk1", q.quote.id)
    local paid = before - pk.bal()
    confirmAll()                               -- saved: the three periods start now
    local t0 = ctx.now()
    local r = rent1(pk.ent())
    local t = r.terms or {}
    local o = vm.getOrder("pk1", "multi_slot", p.orderId).order or {}
    local row = E.peek("TestVM", "pk1", "multi_slot")
    local evPeriods = nil
    for _, ev in ipairs(eventsOf("entitlement.order")) do
        if ev.orderId == p.orderId then evPeriods = ev.periods end
    end
    pk.r, pk.until3 = r, r.paidUntil
    check(q.ok and q.quote.periods == 3 and q.quote.amount == 3 * pk.price and p.ok and paid == 3 * pk.price
        and #row.orders == 1 and row.orders[1].periods == 3 and r.paidUntil == t0 + 3 * DAY
        and t.days == 1 and t.periods == 3 and t.amount == 3 * pk.price and t.price == pk.price
        and o.periods == 3 and o.amount == 3 * pk.price and evPeriods == 3,
        "a new rental paying 3 periods is one payment of 3 x the rent and one order; its lease runs 3 periods from activation")
end
do
    fire("OnTickEvenPaused")
    advance(HOUR)
    local q2 = pk.quote(pk.r.id, 2)
    local q5 = pk.quote(pk.r.id, 5)            -- the product's newer quote replaces q2
    local before = pk.bal()
    local stale = vm.purchase("pk1", q2.quote.id)
    local again = pk.quote(pk.r.id, 2)
    local renew = vm.purchase("pk1", again.quote.id)
    local paid = before - pk.bal()
    confirmAll()
    local r = rent1(pk.ent())
    pk.renew = renew.orderId
    check(q2.ok and q5.ok and q5.quote.amount == 5 * pk.price and stale.ok == false and stale.error == "quote_unknown"
        and again.quote.renewal == true and again.quote.periods == 2 and renew.ok and paid == 2 * pk.price
        and r.paidUntil == pk.until3 + 2 * DAY and (r.terms or {}).periods == 2,
        "a renewal paying 2 periods continues from paidUntil by 2 periods; a payment is bound to its own quote's periods")
end
do
    local view = vm.getOrder("pk1", "multi_slot", pk.renew).order or {}
    local desk = cmd(boss, "admin.entitlements", { action = "orders", username = "pk1" })
    local d1, d2 = (desk.orders or {})[1] or {}, (desk.orders or {})[2] or {}
    local before = pk.bal()
    local rf = vm.refund("pk1", "multi_slot", pk.renew, { reason = "periods back" })
    local r = rent1(pk.ent())
    check(view.refundEffect == "previous" and view.previousUntil == pk.until3 and d1.periods == 2 and d2.periods == 3
        and rf.ok and pk.bal() - before == 2 * pk.price and r.paidUntil == pk.until3 and (r.terms or {}).periods == 3,
        "refunding a 2-period renewal returns all of it and the lease goes back to the paidUntil before it; desk rows say how many periods each paid")
end
do
    local sc = vm.getEntitlement("pk1", "multi_slot")
    local on = vm.setAutoRenew("pk1", "multi_slot", true, sc.entitlement.revision, sc.plan.revision, pk.r.id)
    confirmAll()                               -- the consent is saved
    local before = pk.bal()
    ctx.setNow(pk.until3 + 1000)
    fire("OnTickEvenPaused")                   -- due: the scheduler charges
    local charged = before - pk.bal()
    confirmAll()                               -- saved: the renewal continues inside grace
    local o = E.peek("TestVM", "pk1", "multi_slot").orders[1]
    local s = vm.getEntitlement("pk1", "multi_slot")
    local r = rent1(s.entitlement)
    local off = vm.setAutoRenew("pk1", "multi_slot", false, s.entitlement.revision, s.plan.revision, pk.r.id)
    check(on.ok and charged == pk.price and o.auto == true and o.periods == nil
        and r.paidUntil == pk.until3 + DAY and (r.terms or {}).periods == 1 and off.ok,
        "auto-renew after a several-period order still pays and adds one period")
end

-- 11. instant products (2026-10-04): a payment takes effect in its own commit, with nothing to wait
-- for; only a cancel still writes its off line. Shared state in `ix` (locals budget, see above).
local ix = {}
do
    local reg = vm.registerProduct({ id = "instant_slot", nameKey = "K", defaults = defaults(), instant = true })
    L.credit("in1", "survivor", 20000, "SYSTEM_MINT", { requestId = "ent-fix-in1", reasonCode = "t" })
    ix.ent = function() return vm.getEntitlement("in1", "instant_slot") end
    ix.buy = function(kind, qty, rental)
        local q = vm.quote("in1", "instant_slot", kind, qty, rental)
        if not q.ok then return q end
        return vm.purchase("in1", q.quote.id)
    end
    local bal = L.getBalance("in1", "survivor").available
    local p = ix.buy("permanent", 2)
    local s = p.snapshot or {}
    local e = s.entitlement or { durable = {} }
    local row = E.peek("TestVM", "in1", "instant_slot") or { orders = {} }
    check(reg.ok and p.ok and s.instant == true and e.usable == 2 and e.permanent == 2 and e.pendingQuantity == 0
        and e.state == "active" and e.durable.status == "confirmed" and e.wait == nil and e.pendingOrderId == nil
        and row.pp == nil and (row.orders[1] or {}).activatedAt == ctx.now()
        and L.getBalance("in1", "survivor").available == bal - 2000,
        "an instant purchase is usable in the paying commit: no pending units, no wait, no pp")
    ix.perm = p.orderId
end
do
    local o = vm.getOrder("in1", "instant_slot", ix.perm)
    local seen = {}
    for _, kind in ipairs({ "entitlement.order", "entitlement.activated" }) do
        for _, ev in ipairs(eventsOf(kind)) do
            if ev.orderId == ix.perm then seen[kind] = true end
        end
    end
    local overview = cmd(boss, "admin.entitlements", { action = "plans" })
    check(o.ok and o.known and o.instant == true and o.order.status == "paid" and o.order.activatedAt ~= nil
        and vm.getOrder("ann", "vehicle_slot", o.order.orderId).instant == nil
        and seen["entitlement.order"] and seen["entitlement.activated"]
        and (planRowIn(overview.plans, "instant_slot") or {}).instant == true,
        "an instant order announces its payment and its activation, and getOrder and the overview say it is instant")
end
do
    local t = ctx.now()
    local r = ix.buy("rental", 1)
    local e = (r.snapshot or {}).entitlement or { durable = {} }
    local rv = rent1(e)
    ix.rental = r.orderId
    check(r.ok and rv.state == "active" and rv.paidUntil == t + 7 * DAY and rv.pendingOrderId == nil and e.usable == 3
        and e.rental == 1 and e.pendingQuantity == 0 and e.durable.status == "confirmed" and offLinesOf("in1", "act") == 0
        and (rv.terms or {}).price == 250,
        "an instant rental starts at the payment, with no act line in the journal")
end
do
    advance(DAY)
    local before = rent1(ix.ent().entitlement).paidUntil
    local r = ix.buy("rental", nil, ix.rental)
    local rv = rent1(ix.ent().entitlement)
    check(r.ok and rv.paidUntil == before + 7 * DAY and rv.state == "active" and ix.ent().entitlement.rental == 1,
        "an instant renewal continues from paidUntil at once")
    ctx.setNow(rv.graceUntil + HOUR)          -- past grace
    local t = ctx.now()
    local late = ix.buy("rental", nil, ix.rental)
    check(late.ok and rent1(ix.ent().entitlement).paidUntil == t + 7 * DAY and rent1(ix.ent().entitlement).state == "active",
        "an instant renewal past grace starts again at the payment")
end
do
    local s = ix.ent()
    local on = vm.setAutoRenew("in1", "instant_slot", true, s.entitlement.revision, s.plan.revision, ix.rental)
    local e = (on.snapshot or {}).entitlement or { durable = {} }
    check(on.ok and rent1(e).autoRenewState == "on" and e.durable.status == "confirmed",
        "an instant product's consent is on at once")
    local bal = L.getBalance("in1", "survivor").available
    ix.due = rent1(e).paidUntil
    ctx.setNow(ix.due + 1000)
    fire("OnTickEvenPaused")
    local after = rent1(ix.ent().entitlement)
    check(bal - L.getBalance("in1", "survivor").available == 250 and after.paidUntil == ix.due + 7 * DAY
        and after.state == "active" and after.autoRenewState == "on" and offLinesOf("in1", "act") == 0,
        "the scheduler renews under the unsaved consent and the period continues at once")
end
do
    local s = ix.ent()
    ctx.writerDeny()[E.JOURNAL_FILE] = true
    local denied = vm.setAutoRenew("in1", "instant_slot", false, s.entitlement.revision, s.plan.revision, ix.rental)
    ctx.writerDeny()[E.JOURNAL_FILE] = nil
    local deniedState = rent1((denied.snapshot or {}).entitlement).autoRenewState
    advance(61000)
    fire("OnTickEvenPaused")                   -- the journal works again: the owed off line is written
    check(denied.error == "journal_unavailable" and deniedState == "pending_off" and offLinesOf("in1") == 1
        and rent1(ix.ent().entitlement).autoRenewState == "off",
        "an instant cancel stays pending_off while its off line cannot be written, and is off once it is")
    s = ix.ent()
    vm.setAutoRenew("in1", "instant_slot", true, s.entitlement.revision, s.plan.revision, ix.rental)
    s = ix.ent()
    local off = vm.setAutoRenew("in1", "instant_slot", false, s.entitlement.revision, s.plan.revision, ix.rental)
    check(off.ok and rent1((off.snapshot or {}).entitlement).autoRenewState == "off" and offLinesOf("in1") == 2,
        "an instant cancel writes its off line and is off at once")
end
do
    local last = E.peek("TestVM", "in1", "instant_slot").rentals[1].lease.last
    local back = vm.refund("in1", "instant_slot", last, { reason = "latest period" })
    local e1 = ix.ent().entitlement
    local r2 = ix.buy("rental", 1)
    local mid = ix.ent().entitlement.usable
    local gone = vm.refund("in1", "instant_slot", r2.orderId, { reason = "never wanted" })
    local e2 = ix.ent().entitlement
    check(back.ok and rent1(e1).paidUntil == ix.due and e1.durable.status == "confirmed" and r2.ok and gone.ok
        and mid == e2.usable + 1 and #e2.rentals == 1 and e2.durable.status == "confirmed",
        "an instant refund takes effect at once: the latest period goes back to the one before, a one-period rental goes")
end
do
    local saved = proofSnapshot()
    local bal = L.getBalance("in1", "survivor").available
    local p = ix.buy("permanent", 1)
    local usable = ix.ent().entitlement.usable
    proofRestartFrom(saved)
    check(p.ok and usable == ix.ent().entitlement.usable + 1 and L.getBalance("in1", "survivor").available == bal,
        "a crash before the save takes an instant purchase back together with its money")
end
do
    L.credit("in2", "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-fix-in2", reasonCode = "t" })
    local plain = vm.purchase("in2", vm.quote("in2", "vehicle_slot", "permanent", 1).quote.id)
    local s = plain.snapshot or {}
    local e = s.entitlement or { durable = {} }
    check(plain.ok and s.instant == nil and e.usable == 0 and e.pendingQuantity == 1 and e.durable.status == "pending"
        and E.peek("TestVM", "in2", "vehicle_slot").pp ~= nil and vm.getOrder("in2", "vehicle_slot", plain.orderId).instant == nil,
        "the same purchase of a product that is not instant still waits for its save")
end
do
    -- the non-instant twin: a confirmed rental under a saved consent, cancelled after the last save
    vm.purchase("in2", vm.quote("in2", "vehicle_slot", "rental").quote.id)
    confirmAll()                               -- the payment is saved: the period starts
    confirmAll()
    local s = vm.getEntitlement("in2", "vehicle_slot")
    local twin = rent1(s.entitlement).id
    vm.setAutoRenew("in2", "vehicle_slot", true, s.entitlement.revision, s.plan.revision, twin)
    confirmAll()                               -- the consent is saved; nothing after this is
    advance(61000)                             -- past in1's consent cooldown
    local si = ix.ent()
    vm.setAutoRenew("in1", "instant_slot", true, si.entitlement.revision, si.plan.revision, ix.rental)
    si = ix.ent()
    local instOff = vm.setAutoRenew("in1", "instant_slot", false, si.entitlement.revision, si.plan.revision, ix.rental)
    s = vm.getEntitlement("in2", "vehicle_slot")
    local twinOff = vm.setAutoRenew("in2", "vehicle_slot", false, s.entitlement.revision, s.plan.revision, twin)
    local graceEnd = math.max(rent1(s.entitlement).graceUntil or 0, rent1(ix.ent().entitlement).graceUntil or 0)
    ctx.setNow(graceEnd + HOUR)                -- both past grace, neither cancel saved
    fire("OnTickEvenPaused")
    local kept = vm.getEntitlement("in2", "vehicle_slot").entitlement
    check(instOff.ok and twinOff.ok and #ix.ent().entitlement.rentals == 0 and #kept.rentals == 1
        and rent1(kept).autoRenewState == "pending_off",
        "past grace an instant rental whose cancel is journaled leaves the list without a save; a non-instant one waits for the save")
end

-- 12. the admin order desk (2026-10-04): every account's orders newest first, a cursor, filters, and
-- per order the refund judgement E.refund itself makes. Shared state in `od` (locals budget).
local od = {}
do
    od.page = function(args)
        args.action = "orders"
        return cmd(boss, "admin.entitlements", args)
    end
    for i = 1, 8 do                            -- 24 more orders, all at the same moment: pages cut through a tie
        local who = "pg" .. i
        L.credit(who, "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-" .. who, reasonCode = "t" })
        fire("OnTickEvenPaused")               -- a fresh per-tick budget; the clock stands still
        for _ = 1, 3 do vm.purchase(who, vm.quote(who, "instant_slot", "permanent", 1).quote.id) end
    end
    local denied = cmd(fakePlayer("joe2"), "admin.entitlements", { action = "orders", requestId = "orders-joe" })
    local total, ids = 0, {}
    for _, byUser in pairs(S.modData().entitlements.rows) do
        for _, byProduct in pairs(byUser) do
            for _, row in pairs(byProduct) do total = total + #(row.orders or {}) end
        end
    end
    local all, pages, first, before = {}, 0, nil, nil
    repeat
        local r = od.page({ before = before })
        pages = pages + 1
        first = first or r
        for _, v in ipairs(r.orders or {}) do all[#all + 1] = v end
        local last = (r.orders or {})[#(r.orders or {})]
        before = last and { at = last.at, id = last.orderId } or nil
    until not r.more or pages > 100 or before == nil
    local sorted, unique = true, true
    for i, v in ipairs(all) do
        if ids[v.orderId] then unique = false end
        ids[v.orderId] = true
        local prev = all[i - 1]
        if prev and not (prev.at > v.at or (prev.at == v.at and prev.orderId > v.orderId)) then sorted = false end
    end
    check(denied.ok == false and denied.error == "forbidden" and denied.orders == nil and first.ok and first.more == true
        and #first.orders == E.ORDERS_PAGE and total > E.ORDERS_PAGE and #all == total and sorted and unique
        and pages == math.ceil(total / E.ORDERS_PAGE),
        "without a filter the desk pages through every account's orders newest first, 50 at a time, each exactly once; a reader without the role gets nothing")
end
do
    L.credit("od1", "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-od1", reasonCode = "t" })
    fire("OnTickEvenPaused")
    local a = vm.purchase("od1", vm.quote("od1", "instant_slot", "permanent", 1).quote.id)
    local b = vm.purchase("od1", vm.quote("od1", "instant_slot", "permanent", 1).quote.id)
    local r = od.page({ username = "od1" })
    local x, y = (r.orders or {})[1] or {}, (r.orders or {})[2] or {}
    local hi = a.orderId > b.orderId and a.orderId or b.orderId
    check(a.ok and b.ok and #r.orders == 2 and r.more == false and r.filter.username == "od1" and x.at == y.at
        and x.orderId == hi and x.username == "od1" and x.sourceMod == "TestVM" and x.productId == "instant_slot"
        and x.nameKey == "K" and x.instant == true and x.durable == nil and x.kind == "permanent" and x.quantity == 1
        and x.status == "paid" and x.txId ~= nil and x.refundable == true and x.refundEffect == "units" and x.rentalNo == nil,
        "two orders at the same time come by order id, highest first; a row says who, what, which product and whether it can be refunded")
    local byProduct = od.page({ productId = "instant_slot" })
    local onlyProduct, users = true, {}
    for _, v in ipairs(byProduct.orders or {}) do
        if v.productId ~= "instant_slot" then onlyProduct = false end
        users[v.username] = true
    end
    check(byProduct.ok and onlyProduct and users.od1 and users.in1 and od.page({ username = "" }).error == "invalid_args"
        and od.page({ sourceMod = "bad mod!" }).error == "invalid_args" and od.page({ before = { at = "x", id = "1" } }).error == "invalid_args"
        and od.page({ before = { at = 1, id = "" } }).error == "invalid_args",
        "filters narrow the list; a malformed account, source or cursor is refused")
end
do
    L.credit("rf9", "survivor", 50000, "SYSTEM_MINT", { requestId = "ent-rf9", reasonCode = "t" })
    od.buy = function(prod, kind, qty, rental)
        fire("OnTickEvenPaused")               -- a fresh per-tick budget for the source
        local q = vm.quote("rf9", prod, kind, qty, rental)
        if not q.ok then return q end
        return vm.purchase("rf9", q.quote.id)
    end
    od.row = function(orderId)
        for _, v in ipairs(od.page({ username = "rf9" }).orders or {}) do
            if v.orderId == orderId then return v end
        end
        return {}
    end
    od.refund = function(prod, orderId) return vm.refund("rf9", prod, orderId, { reason = "desk" }) end
    local p = od.buy("instant_slot", "permanent", 1)
    local before = od.row(p.orderId)
    local res = od.refund("instant_slot", p.orderId)
    local after = od.row(p.orderId)
    check(before.refundable == true and before.refundEffect == "units" and res.ok and after.status == "refunded"
        and after.refundable == false and after.refundEffect == nil and (after.refund or {}).amount == before.amount
        and (after.refund or {}).txId ~= nil,
        "a permanent order is refundable for its units; once refunded the row says so and offers nothing more")
end
do
    local a = od.buy("instant_slot", "rental", 1)
    local untilA = rent1(vm.getEntitlement("rf9", "instant_slot").entitlement).paidUntil
    local b = od.buy("instant_slot", "rental", nil, a.orderId)
    local ra, rb = od.row(a.orderId), od.row(b.orderId)
    local refusedA = od.refund("instant_slot", a.orderId)
    local resB = od.refund("instant_slot", b.orderId)
    local back = rent1(vm.getEntitlement("rf9", "instant_slot").entitlement)
    check(a.ok and b.ok and ra.refundable == false and refusedA.error == "refund_not_latest" and rb.refundable == true
        and rb.refundEffect == "previous" and rb.previousUntil == untilA and rb.rentalNo == 1 and ra.rentalNo == 1
        and rb.renewal == true and resB.ok and back.paidUntil == untilA,
        "an earlier period is not refundable, the latest goes back to the period before, exactly as the row said")
    local ra2 = od.row(a.orderId)
    local resA = od.refund("instant_slot", a.orderId)
    local ra3 = od.row(a.orderId)
    check(ra2.refundable == true and ra2.refundEffect == "remove" and ra2.previousUntil == nil and resA.ok
        and #vm.getEntitlement("rf9", "instant_slot").entitlement.rentals == 0 and ra3.rentalNo == nil,
        "a one-period rental is removed by its refund, as the row said, and its rows lose the rental number")
end
do
    local c = od.buy("instant_slot", "rental", 1)
    ctx.setNow(rent1(vm.getEntitlement("rf9", "instant_slot").entitlement).graceUntil + HOUR)
    for _ = 1, 10 do
        advance(1000)
        fire("OnTickEvenPaused")
    end
    local rc = od.row(c.orderId)
    local bal = L.getBalance("rf9", "survivor").available
    local resC = od.refund("instant_slot", c.orderId)
    check(c.ok and #vm.getEntitlement("rf9", "instant_slot").entitlement.rentals == 0 and rc.refundable == true
        and rc.refundEffect == "money" and rc.rentalNo == nil and resC.ok
        and L.getBalance("rf9", "survivor").available == bal + rc.amount,
        "an order of a rental that already ended gives the money back only, as the row said")
end
do
    local d = od.buy("vehicle_slot", "rental", 1)
    local rd = od.row(d.orderId)
    local resD = od.refund("vehicle_slot", d.orderId)
    local e = od.buy("vehicle_slot", "rental", 1)
    confirmAll()
    confirmAll()
    local paidUntil = rent1(vm.getEntitlement("rf9", "vehicle_slot").entitlement).paidUntil
    local f = od.buy("vehicle_slot", "rental", nil, e.orderId)
    local re, rf = od.row(e.orderId), od.row(f.orderId)
    local resF = od.refund("vehicle_slot", f.orderId)
    local kept = vm.getEntitlement("rf9", "vehicle_slot").entitlement
    check(rd.refundable == true and rd.refundEffect == "cancel" and rd.instant == false and (rd.durable or {}).status == "pending"
        and resD.ok and e.ok and f.ok and re.refundable == false and rf.refundEffect == "previous" and rf.previousUntil == paidUntil
        and resF.ok and #kept.rentals == 1 and rent1(kept).paidUntil == paidUntil and rent1(kept).pendingOrderId == nil,
        "a rental still waiting for its save is cancelled; a pending renewal goes back to the running period; rows of a saving product carry their save state")
    local s = vm.getEntitlement("rf9", "vehicle_slot")
    local o1, o2 = s.orders[1] or {}, s.orders[2] or {}
    check(o1.orderId == f.orderId and o1.refundable == false and o1.txId ~= nil and o2.orderId == e.orderId
        and o2.refundable == true and o2.refundEffect == "remove" and o2.rentalNo == 1,
        "the account snapshot's orders carry the same refund judgement, rental number and payment transaction")
    -- the saved payment of e refunded before the next save: the row must say the refund waits
    local resE = od.refund("vehicle_slot", e.orderId)
    local rowE = od.row(e.orderId)
    local instantRefunded = nil
    for _, v in ipairs(od.page({ username = "rf9", productId = "instant_slot" }).orders or {}) do
        if v.status == "refunded" and instantRefunded == nil then instantRefunded = v end
    end
    check(resE.ok and rowE.status == "refunded" and (rowE.durable or {}).status == "confirmed"
        and type(rowE.refund) == "table" and type(rowE.refund.durable) == "table" and rowE.refund.durable.status ~= "confirmed"
        and instantRefunded ~= nil and instantRefunded.refund ~= nil and instantRefunded.refund.durable == nil,
        "a refund carries its own save state apart from the payment's; an instant product's refund carries none")
end

-- 13. products that stand still while their mod is missing (2026-10-06, API rev 4): a start that does
-- not register a freezeWhenAbsent product freezes its rentals once the registration window closes;
-- registering it again moves every lease by the frozen time. A start without a product is a reload
-- of ECEntitlementPlans (its registry is process memory) and OnServerStarted. Shared state in `fz`.
local fz = {}
do
    fz.src = V.registerSource({ modId = "TestWatch", currencies = { "survivor" }, reasonCodes = REASONS })
    fz.register = function(id)
        return fz.src.registerProduct({ id = id, nameKey = "K", defaults = defaults(), instant = true,
            freezeWhenAbsent = id == "frz_slot" or nil })
    end
    fz.restart = function(products)            -- a new process: only `products` register, before the start
        dofile(ctx.media .. "/server/MinidoracatEconomy/ECEntitlementPlans.lua")
        for _, id in ipairs(products) do fz.register(id) end
        fire("OnServerStarted")
    end
    fz.tick = function(ms)
        advance(ms or 1000)
        fire("OnTickEvenPaused")
    end
    fz.ent = function(u) return fz.src.getEntitlement(u, "frz_slot").entitlement end
    fz.lease = function(u)
        local row = E.peek("TestWatch", u, "frz_slot")
        return row and row.rentals[1] and row.rentals[1].lease
    end
    fz.rent = function(u, p)
        L.credit(u, "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-frz-" .. u, reasonCode = "t" })
        fz.tick()
        return fz.src.purchase(u, fz.src.quote(u, p or "frz_slot", "rental").quote.id)
    end
    fz.audits = function(action)
        local n = 0
        for _, a in ipairs(EC.Export.auditEntries()) do
            if a.action == action and a.target == "TestWatch/frz_slot" and a.admin == "SYSTEM" then n = n + 1 end
        end
        return n
    end
    local bad = fz.src.registerProduct({ id = "frz_slot", nameKey = "K", defaults = defaults(), freezeWhenAbsent = "yes" })
    local reg = fz.register("frz_slot")
    check(bad.field == "freezeWhenAbsent" and reg.ok and P.row("TestWatch", "frz_slot").freeze == true
        and fz.register("plain_slot").ok and P.row("TestWatch", "plain_slot").freeze == nil
        and V.API_REVISION >= 4 and V.CAPABILITIES.freeze == true,
        "freezeWhenAbsent must be a boolean and is kept on the plan row; the facade is rev 4 with freeze")
end
do
    fz.rent("fz2")                             -- fz2 will be an hour into grace when the mod goes
    advance(6 * DAY + 12 * HOUR)
    local r = fz.rent("fz1")                   -- fz1: a renewed rental under a consent, and a bought unit
    fz.tick()
    fz.src.purchase("fz1", fz.src.quote("fz1", "frz_slot", "rental", nil, r.orderId).quote.id)
    fz.tick()
    local s = fz.src.getEntitlement("fz1", "frz_slot")
    fz.src.setAutoRenew("fz1", "frz_slot", true, s.entitlement.revision, s.plan.revision, r.orderId)
    fz.tick()
    fz.src.purchase("fz1", fz.src.quote("fz1", "frz_slot", "permanent", 1).quote.id)
    fz.rent("fz3", "plain_slot")               -- an unflagged product, missing too
    ctx.setNow(fz.lease("fz2").paidUntil + HOUR)
    fz.tick()
    fz.bal, fz.orders = L.getBalance("fz1", "survivor").available, #E.peek("TestWatch", "fz1", "frz_slot").orders
    fz.p1, fz.p2, fz.g2 = fz.lease("fz1").paidUntil, fz.lease("fz2").paidUntil, fz.lease("fz2").paidUntil + 24 * HOUR
    fz.prev = E.peek("TestWatch", "fz1", "frz_slot").orders[2].prev.paidUntil
    fz.t1 = ctx.now()
    fz.restart({})                             -- neither product registers
    fz.tick(30000)
    check(P.row("TestWatch", "frz_slot").frozenAt == nil and #E.peek("TestWatch", "fz2", "frz_slot").rentals == 1
        and fz.lease("fz2").phase == "grace" and fz.lease("fz1").paidUntil == fz.p1,
        "inside the registration window a missing flagged product is not frozen yet, and nothing runs for it")
end
do
    fz.tick(31000)                             -- the window closes
    local d = ctx.now() - fz.t1
    local e1, e2 = fz.ent("fz1"), fz.ent("fz2")
    check(P.row("TestWatch", "frz_slot").frozenAt == fz.t1 and P.row("TestWatch", "plain_slot").frozenAt == nil
        and rent1(e1).state == "frozen" and rent1(e2).state == "frozen" and rent1(e1).paidUntil == fz.p1 + d
        and rent1(e2).graceUntil == fz.g2 + d and e1.permanent == 1 and rent1(e1).autoRenew == true
        and fz.audits("entitlement.freeze") == 1 and #eventsOf("entitlement.freeze") == 1,
        "after the window it is frozen from the start: rentals read frozen with their times as if back now, one audit line")
end
do
    for _ = 1, 30 do fz.tick(DAY) end
    local row1, row2 = E.peek("TestWatch", "fz1", "frz_slot"), E.peek("TestWatch", "fz2", "frz_slot")
    check(L.getBalance("fz1", "survivor").available == fz.bal and #row1.orders == fz.orders
        and row1.rentals[1].lease.paidUntil == fz.p1 and row1.rentals[1].lease.reminded == nil
        and (row1.notice or {}).code ~= "renewal_due" and #row2.rentals == 1 and row2.rentals[1].lease.paidUntil == fz.p2
        and #E.peek("TestWatch", "fz3", "plain_slot").rentals == 0,
        "30 frozen days: nothing expires, is charged or reminded; a missing product without the flag runs out as before")
end
do
    fz.restart({})
    fz.tick(61000)
    check(P.row("TestWatch", "frz_slot").frozenAt == fz.t1 and rent1(fz.ent("fz1")).state == "frozen"
        and fz.audits("entitlement.freeze") == 1,
        "frozen across another start without the product, still from the first one")
end
do
    local t2 = ctx.now()
    local reg = fz.register("frz_slot")        -- late: after the window
    local again = fz.register("frz_slot")
    local s1 = fz.src.getEntitlement("fz1", "frz_slot")
    local e1, e2 = s1.entitlement, fz.ent("fz2")
    check(reg.ok and again.ok and P.row("TestWatch", "frz_slot").frozenAt == nil
        and rent1(e1).state == "active" and rent1(e1).paidUntil - t2 == fz.p1 - fz.t1 and rent1(e1).autoRenewState == "on"
        and e1.usable == 2 and rent1(e2).state == "grace" and rent1(e2).graceUntil - t2 == fz.g2 - fz.t1
        and s1.orders[2].previousUntil == fz.prev + (t2 - fz.t1) and fz.audits("entitlement.thaw") == 1
        and #eventsOf("entitlement.thaw") == 1,
        "registered again, every lease (and the period a refund goes back to) moves by the frozen time, once; the consent stays")
end
do
    local due = fz.lease("fz1").paidUntil
    ctx.setNow(due - HOUR)
    fz.tick()
    local reminded = (E.peek("TestWatch", "fz1", "frz_slot").notice or {}).code
    ctx.setNow(due + 1000)
    fz.tick()
    check(reminded == "renewal_due" and fz.bal - L.getBalance("fz1", "survivor").available == 250
        and fz.lease("fz1").paidUntil == due + 7 * DAY and #E.peek("TestWatch", "fz2", "frz_slot").rentals == 0,
        "the schedule runs again: the reminder, one renewal from the moved paidUntil, the rental in grace ends")
end
do
    fz.restart({})
    fz.tick(30000)
    local before = fz.lease("fz1").paidUntil
    local reg = fz.register("frz_slot")        -- inside the window
    fz.tick(61000)
    check(reg.ok and P.row("TestWatch", "frz_slot").frozenAt == nil and fz.lease("fz1").paidUntil == before
        and rent1(fz.ent("fz1")).state == "active",
        "a product that registers inside the window is never frozen and its leases do not move")
end
do
    fz.restart({})
    fz.tick(61000)
    local frozenAt, before = P.row("TestWatch", "frz_slot").frozenAt, fz.lease("fz1").paidUntil
    ctx.setNow(frozenAt - HOUR)                -- the clock went back
    fz.restart({ "frz_slot", "plain_slot" })   -- registered before ModData is ready: E.init thaws
    check(frozenAt ~= nil and P.row("TestWatch", "frz_slot").frozenAt == nil and fz.lease("fz1").paidUntil == before,
        "a product registered before the start thaws there; a clock set back moves nothing")
    ctx.setNow(frozenAt + DAY)
end

-- 14. a plan change that stops charging a consent (2026-11-15): the owner is told stage by stage -
-- paused, the reminder, due, half the grace - once each (lease.told), and the current stage again on
-- each new login while it stays paused (2026-11-16), only while online and placed;
-- at grace end the consent lapses, the rental leaves and "ended" waits in row.ends for the owner
-- (2026-11-16). The source can preview how many consents a change would pause. Shared state in `tm`.
local tm = {}
do
    tm.p1, tm.p2, tm.p3 = fakePlayer("tm1"), fakePlayer("tm2"), fakePlayer("tm3")
    tm.p2.current = nil                        -- online, not placed in the world yet
    ctx.setOnline({ ann, bob, boss, tm.p1, tm.p2 })
    tm.reg = vm.registerProduct({ id = "terms_slot", nameKey = "K", defaults = defaults(), instant = true })
    tm.vals = function(over)
        local t = {}
        for k, v in pairs(P.row("TestVM", "terms_slot").values) do t[k] = v end
        for k, v in pairs(over or {}) do t[k] = v end
        return t
    end
    tm.tick = function()
        for _ = 1, 4 do
            advance(1000)
            fire("OnTickEvenPaused")
        end
    end
    tm.heard = function(p)                     -- every entitlement.notice sent to p since the last clearSent
        local out = {}
        for _, r in ipairs(ctx.sent()) do
            if r.player == p and r.command == "entitlement.notice" then out[#out + 1] = r.args end
        end
        return out
    end
    tm.codes = function(p)
        local out = {}
        for _, a in ipairs(tm.heard(p)) do out[#out + 1] = a.code end
        return table.concat(out, ",")
    end
    tm.rent = function(u, consent)
        L.credit(u, "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-tm-" .. u, reasonCode = "t" })
        local r = vm.purchase(u, vm.quote(u, "terms_slot", "rental").quote.id)
        if consent then
            local s = vm.getEntitlement(u, "terms_slot")
            vm.setAutoRenew(u, "terms_slot", true, s.entitlement.revision, s.plan.revision, r.orderId)
        end
        return r.orderId
    end
    tm.lease = function(u) return E.peek("TestVM", u, "terms_slot").rentals[1].lease end
    tm.bal = function(u) return L.getBalance(u, "survivor").available end
    tm.order = {}
    for _, u in ipairs({ "tm1", "tm2", "tm3" }) do tm.order[u] = tm.rent(u, true) end
    tm.rent("tm4", false)                      -- no consent: nothing to pause
    tm.tick()
    ctx.clearSent()
    local r0 = P.row("TestVM", "terms_slot").revision
    local plans0 = #eventsOf("entitlement.plan")
    local audits0 = #EC.Export.auditEntries()
    local pv = vm.previewPlan("terms_slot", tm.vals({ rentalPrice = 300 }))
    local same = vm.previewPlan("terms_slot", tm.vals())
    local grace = vm.previewPlan("terms_slot", tm.vals({ graceHours = 48, permanentPrice = 900 }))
    check(tm.reg.ok and pv.ok and pv.updated == true and pv.revision == r0 and pv.pausedConsents == 3
        and pv.pausedAccounts == 3 and pv.resumedConsents == 0 and pv.changed[1] == "rentalPrice"
        and same.ok and same.updated == false and same.pausedConsents == 0 and #same.changed == 0
        and grace.ok and grace.updated == true and grace.pausedConsents == 0,
        "a preview counts the running consents a change would pause, on how many accounts; same terms or grace / permanent fields pause none")
    check(vm.previewPlan("nope", tm.vals()).error == "unknown_product"
        and vm.previewPlan("terms_slot", tm.vals({ rentalPrice = 0 })).field == "rentalPrice"
        and vm.previewPlan("terms_slot", tm.vals({ rentalCurrency = "gold" })).ok == false
        and P.row("TestVM", "terms_slot").revision == r0 and #eventsOf("entitlement.plan") == plans0
        and #EC.Export.auditEntries() == audits0 and #tm.heard(tm.p1) == 0,
        "a preview refuses what setPlan refuses and changes nothing: no revision, event, audit line or notice")
    tm.set = vm.setPlan("terms_slot", tm.vals({ rentalPrice = 300 }), { expectedRevision = pv.revision })
    tm.paid1 = tm.lease("tm1").paidUntil
end
do
    tm.bal1 = tm.bal("tm1")
    tm.tick()
    local a = tm.heard(tm.p1)[1] or {}
    check(tm.set.ok and tm.set.pausedConsents == 3 and tm.set.pausedAccounts == 3 and tm.set.resumedConsents == 0
        and #tm.heard(tm.p1) == 1 and a.code == "paused" and a.sourceMod == "TestVM" and a.productId == "terms_slot"
        and a.nameKey == "K" and a.sourceNameKey == "IGUI_Test_Source" and a.paidUntil == tm.paid1
        and a.graceUntil == tm.paid1 + 24 * HOUR and tm.lease("tm1").told == 1,
        "setPlan answers the preview's counts and the owner online hears paused once, with the product, source and end")
    check(#tm.heard(tm.p2) == 0 and tm.lease("tm2").told == nil and tm.lease("tm3").told == nil
        and #tm.heard(ann) == 0 and #tm.heard(bob) == 0,
        "an owner not placed in the world or offline is not told yet (and not marked told); other players hear nothing")
    tm.tick()
    tm.p2.current = {}
    tm.tick()
    local overview = cmd(boss, "admin.entitlements", { action = "plans" })
    check(#tm.heard(tm.p1) == 1 and tm.codes(tm.p2) == "paused" and tm.lease("tm2").told == 1
        and (planRowIn(overview.plans, "terms_slot") or {}).pausedConsents == 3
        and (planRowIn(overview.plans, "vehicle_slot") or {}).pausedConsents == nil,
        "the same stage is not told twice; once placed the owner hears it; the admin overview counts the paused consents")
end
do
    ctx.setNow(tm.paid1 - 24 * HOUR + 1000)   -- the reminder window
    tm.tick()
    ctx.setNow(tm.paid1 + 1000)               -- due, not renewed
    tm.tick()
    local due = tm.heard(tm.p1)[3] or {}
    ctx.setNow(tm.paid1 + 12 * HOUR + 1000)   -- half the grace
    tm.tick()
    ctx.setNow(tm.paid1 + 24 * HOUR + 1000)   -- past grace: the consent lapses
    tm.lauto = E.peek("TestVM", "tm3", "terms_slot").rentals[1].auto
    tm.tick()
    tm.tick()
    check(tm.codes(tm.p1) == "paused,paused,due,due,ended" and due.graceUntil == tm.paid1 + 24 * HOUR
        and tm.bal("tm1") == tm.bal1 and #E.peek("TestVM", "tm1", "terms_slot").rentals == 0 and offLinesOf("tm1") == 1,
        "each stage is told once: the reminder, due with the grace end, half the grace, ended; nothing is charged; the consent lapses with its off line and the rental ends")
    local row3 = E.peek("TestVM", "tm3", "terms_slot")
    check(tm.lauto.on == true and #row3.rentals == 0 and #(row3.ends or {}) == 1 and row3.ends[1].code == "ended"
        and offLinesOf("tm3") == 1 and #E.peek("TestVM", "tm2", "terms_slot").rentals == 0,
        "an offline owner's lapsed rental leaves at the end of grace; the ended notice waits on the row for the owner")
    fire("OnServerStarted")
    tm.tick()
    ctx.setOnline({ ann, bob, boss, tm.p1, tm.p2, tm.p3 })
    tm.tick()
    tm.tick()
    check(#tm.heard(tm.p1) == 5 and tm.codes(tm.p3) == "ended" and #E.peek("TestVM", "tm3", "terms_slot").rentals == 0,
        "a restart tells nothing again; an owner offline the whole time hears only ended, once, after login, from the row (the rental left at grace end)")
    local bal3 = tm.bal("tm3")
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 250 }))
    tm.tick()
    check(tm.bal("tm1") == tm.bal1 and tm.bal("tm3") == bal3 and #tm.heard(tm.p3) == 1
        and vm.quote("tm3", "terms_slot", "rental", nil, tm.order.tm3).error == "rental_unknown",
        "the plan back at the old terms charges no lapsed consent, and the ended rental cannot be renewed")
end
do
    tm.o5 = tm.rent("tm1", true)               -- a new rental for tm1
    tm.r5 = function()
        for _, r in ipairs(E.peek("TestVM", "tm1", "terms_slot").rentals) do
            if r.id == tm.o5 then return r end
        end
        return {}
    end
    ctx.clearSent()
    local off = vm.previewPlan("terms_slot", tm.vals({ rentalEnabled = false }))
    vm.setPlan("terms_slot", tm.vals({ rentalEnabled = false }))
    tm.tick()
    local still = vm.previewPlan("terms_slot", tm.vals({ autoRenewAllowed = false }))
    local back = vm.previewPlan("terms_slot", tm.vals({ rentalEnabled = true }))
    vm.setPlan("terms_slot", tm.vals({ rentalEnabled = true }))
    tm.tick()
    check(off.pausedConsents == 1 and still.pausedConsents == 0 and back.resumedConsents == 1
        and tm.codes(tm.p1) == "paused_off,resumed" and tm.r5().lease.told == nil,
        "rentals switched off pause a consent, told as stopped by the server (expired ones are not counted, a paused one is not paused again); back on, the owner hears resumed")
    vm.setPlan("terms_slot", tm.vals({ autoRenewAllowed = false }))
    tm.tick()
    vm.setPlan("terms_slot", tm.vals({ autoRenewAllowed = true }))
    tm.tick()
    vm.setPlan("terms_slot", tm.vals({ graceHours = 48, permanentPrice = 900 }))
    tm.tick()
    check(tm.codes(tm.p1) == "paused_off,resumed,paused_off,resumed" and #tm.heard(tm.p2) == 0,
        "auto-renew not allowed pauses it too, told as stopped; grace or permanent fields tell nothing; only the owner hears")
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 350 }))
    tm.tick()
    advance(61000)
    local s = vm.getEntitlement("tm1", "terms_slot")
    local again = vm.setAutoRenew("tm1", "terms_slot", true, s.entitlement.revision, s.plan.revision, tm.o5)
    tm.tick()
    check(again.ok and tm.codes(tm.p1) == "paused_off,resumed,paused_off,resumed,paused" and tm.r5().lease.told == nil,
        "a consent the owner gives again to the new terms is not announced as resumed")
end
do
    tm.rent("tm6", true)                       -- offline owner; the source is off when grace ends
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 360 }))
    tm.tick()
    local l6 = tm.lease("tm6")
    G.setSource("TestVM", { enabled = false }, "boss", "entitlement test")
    ctx.setNow(l6.paidUntil + l6.G + 1000)
    tm.tick()
    local row6 = E.peek("TestVM", "tm6", "terms_slot")
    local gone6 = #row6.rentals == 0 and (row6.ends or {})[1] ~= nil and row6.ends[1].code == "ended"
    G.setSource("TestVM", { enabled = true }, "boss", "entitlement test")
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 350 }))
    local bal6 = tm.bal("tm6")
    advance(E.SYSTEM_RETRY_MS + 1000)
    tm.tick()
    check(gone6 and offLinesOf("tm6") == 1 and tm.bal("tm6") == bal6,
        "a consent the plan stopped lapses when grace ends even while its source is off, and the rental leaves; the plan back later charges nothing")
end
do
    tm.rent("tm7", true)                       -- offline owner; the lapse never reaches a save
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 370 }))
    tm.tick()
    local saved = proofSnapshot()
    local l7 = tm.lease("tm7")
    ctx.setNow(l7.paidUntil + l7.G + 1000)
    tm.tick()
    proofRestartFrom(saved)                    -- the save still has the consent on; the journal has the lapse
    local kept = E.peek("TestVM", "tm7", "terms_slot").rentals[1] or {}
    tm.tick()
    tm.p7 = fakePlayer("tm7")
    ctx.clearSent()
    ctx.setOnline({ ann, bob, boss, tm.p1, tm.p2, tm.p3, tm.p7 })
    tm.tick()
    tm.tick()
    check((kept.auto or {}).on == false and kept.auto.why == "lapsed_terms" and offLinesOf("tm7") == 1
        and tm.codes(tm.p7) == "ended" and #E.peek("TestVM", "tm7", "terms_slot").rentals == 0,
        "a lapse replayed from the journal after a crash still leaves its offline owner an ended notice")
end
do
    tm.p8 = fakePlayer("tm8")
    ctx.setOnline({ ann, bob, boss, tm.p1, tm.p2, tm.p3, tm.p7, tm.p8 })
    tm.rent("tm8", true)
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 380 }))
    tm.tick()
    local l8 = tm.lease("tm8")
    local realReader = getFileReader
    getFileReader = function(path, create)      -- the lapse's off line cannot be read back
        if path == E.JOURNAL_FILE then error("java.io.IOException: read back") end
        return realReader(path, create)
    end
    ctx.clearSent()
    ctx.setNow(l8.paidUntil + l8.G + 1000)
    tm.tick()
    tm.tick()
    local owed = tm.codes(tm.p8)
    getFileReader = realReader
    advance(E.JOURNAL_RETRY_MS + 1000)
    tm.tick()
    tm.tick()
    check(owed == "" and tm.codes(tm.p8) == "ended" and #E.peek("TestVM", "tm8", "terms_slot").rentals == 0,
        "ended waits until the lapse is in the journal: a crash before that would bring the consent back")
end
do
    tm.p9, tm.p10 = fakePlayer("tm9"), fakePlayer("tm10")
    ctx.setOnline({ ann, bob, boss, tm.p9, tm.p10 })
    tm.rent("tm9", true)
    tm.rent("tm10", true)
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 390 }))
    tm.tick()                                  -- both hear paused
    ctx.setOnline({ ann, bob, boss, tm.p10 })  -- tm9 leaves
    local l9, l10 = tm.lease("tm9"), tm.lease("tm10")
    local bal9, bal10 = tm.bal("tm9"), tm.bal("tm10")
    ctx.setNow(l10.paidUntil + 1000)
    tm.tick()                                  -- tm10 hears due
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 380 }))   -- back inside grace
    tm.tick()
    check(tm.codes(tm.p10) == "paused,due,resumed" and bal10 - tm.bal("tm10") == 380
        and tm.lease("tm10").paidUntil > l10.paidUntil and tm.lease("tm10").told == nil,
        "the plan back inside grace: the online owner hears resumed, then the agreed terms are charged once")
    ctx.setOnline({ ann, bob, boss, tm.p9, tm.p10 })
    tm.tick()
    check(bal9 - tm.bal("tm9") == 380 and tm.lease("tm9").paidUntil > l9.paidUntil
        and tm.codes(tm.p9) == "paused,resumed" and tm.lease("tm9").told == nil,
        "an owner away when the plan came back and renewed hears resumed after login: the last word was not 'no charge'")
end
do
    -- each new login hears the current paused stage once more until the owner acts (user 2026-11-16);
    -- a login is a new player object
    local login = function(u, others)
        local p = fakePlayer(u)
        local list = { ann, bob, boss, p }
        for _, o in ipairs(others or {}) do list[#list + 1] = o end
        ctx.setOnline(list)
        return p
    end
    ctx.setOnline({ ann, bob, boss })
    tm.o13, tm.o14, tm.o15 = tm.rent("tm13", true), tm.rent("tm14", true), tm.rent("tm15", true)
    local p13 = login("tm13")
    ctx.clearSent()
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 395 }))
    tm.tick()
    tm.tick()
    local p13b = login("tm13")
    tm.tick()
    tm.tick()
    check(tm.codes(p13) == "paused" and tm.codes(p13b) == "paused" and tm.lease("tm13").told == 1,
        "each login hears the paused stage once, however many visits it stays")
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 395, autoRenewAllowed = false }))
    tm.tick()
    local p13c = login("tm13")
    tm.tick()
    tm.tick()
    check(tm.codes(p13b) == "paused" and tm.codes(p13c) == "paused_off",
        "a consent stopped by the server is repeated on login too, told as stopped")
    vm.setPlan("terms_slot", tm.vals({ autoRenewAllowed = true }))   -- the price stays changed
    tm.tick()
    advance(61000)
    local s = vm.getEntitlement("tm13", "terms_slot")
    local agreed = vm.setAutoRenew("tm13", "terms_slot", true, s.entitlement.revision, s.plan.revision, tm.o13)
    tm.tick()
    local p13d = login("tm13")
    tm.tick()
    check(agreed.ok and tm.codes(p13c) == "paused_off" and tm.codes(p13d) == "" and tm.lease("tm13").told == nil,
        "once the owner agrees to the new terms no login hears it again")
    local p15 = login("tm15")
    tm.tick()
    s = vm.getEntitlement("tm15", "terms_slot")
    local off = vm.setAutoRenew("tm15", "terms_slot", false, s.entitlement.revision, s.plan.revision, tm.o15)
    tm.tick()
    local p15b = login("tm15")
    tm.tick()
    check(tm.codes(p15) == "paused" and off.ok and tm.codes(p15b) == "" and tm.lease("tm15").told == nil,
        "once the owner switches auto-renew off no login hears it again")
    local p14 = login("tm14")
    tm.tick()
    local paid14 = tm.lease("tm14").paidUntil
    local bought = vm.purchase("tm14", vm.quote("tm14", "terms_slot", "rental", nil, tm.o14).quote.id)
    tm.tick()
    local l14 = tm.lease("tm14")
    local p14b = login("tm14")
    tm.tick()
    tm.tick()
    check(bought.ok and l14.paidUntil > paid14 and l14.hush == true and tm.codes(p14) == "paused,paused"
        and tm.codes(p14b) == "",
        "paid by hand while paused: the new period is told once, then no login hears it again")
    ctx.setNow(l14.paidUntil - 24 * HOUR + 1000)   -- the new period's reminder window
    tm.tick()
    local p14c = login("tm14")
    tm.tick()
    check(tm.codes(p14b) == "paused" and tm.codes(p14c) == "" and tm.lease("tm14").told == 2,
        "a period paid by hand still hears each new stage once, without login repeats")
    advance(61000)
    s = vm.getEntitlement("tm14", "terms_slot")
    local again14 = vm.setAutoRenew("tm14", "terms_slot", true, s.entitlement.revision, s.plan.revision, tm.o14)
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 396 }))
    tm.tick()
    local p14d = login("tm14")
    tm.tick()
    tm.tick()
    check(again14.ok and tm.lease("tm14").hush == nil and tm.codes(p14c) == "paused" and tm.codes(p14d) == "paused",
        "agreeing again ends the hand-paid hush: a later plan change is repeated on login again")
    local agreed16 = P.row("TestVM", "terms_slot").values.rentalPrice
    tm.o16 = tm.rent("tm16", true)
    local p16 = login("tm16")
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = agreed16 + 1 }))
    tm.tick()
    vm.purchase("tm16", vm.quote("tm16", "terms_slot", "rental", nil, tm.o16).quote.id)
    tm.tick()
    local hushed = tm.lease("tm16").hush
    ctx.setOnline({ ann, bob, boss })
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = agreed16 }))   -- back while the owner is away
    tm.tick()
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = agreed16 + 2 }))
    tm.tick()
    local p16b = login("tm16")
    tm.tick()
    tm.tick()
    local p16c = login("tm16")
    tm.tick()
    check(hushed == true and tm.codes(p16) == "paused,paused" and tm.lease("tm16").hush == nil
        and tm.codes(p16b) == "paused" and tm.codes(p16c) == "paused",
        "a plan back ends the hand-paid hush even unheard: a new pause is repeated on each login")
    ctx.setOnline({ ann, bob, boss })
end
do
    tm.rent("tm11", true)                      -- offline owner who stays away past the notice's keep
    vm.setPlan("terms_slot", tm.vals({ rentalPrice = 400 }))
    tm.tick()
    local l11 = tm.lease("tm11")
    ctx.setNow(l11.paidUntil + l11.G + 1000)
    tm.tick()
    local owed = #(E.peek("TestVM", "tm11", "terms_slot").ends or {})
    advance(E.ENDED_KEEP_MS + 1000)
    tm.tick()
    tm.p11 = fakePlayer("tm11")
    ctx.clearSent()
    ctx.setOnline({ ann, bob, boss, tm.p9, tm.p10, tm.p11 })
    tm.tick()
    check(owed == 1 and E.peek("TestVM", "tm11", "terms_slot").ends == nil and tm.codes(tm.p11) == "",
        "an ended notice its owner never logged in for is dropped after E.ENDED_KEEP_MS")
    local pv = vm.registerProduct({ id = "terms_prov", nameKey = "K", defaults = defaults(), instant = true })
    tm.p12 = fakePlayer("tm12")
    ctx.setOnline({ ann, bob, boss, tm.p12 })
    L.credit("tm12", "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-tm-tm12", reasonCode = "t" })
    local p12 = vm.purchase("tm12", vm.quote("tm12", "terms_prov", "rental").quote.id)
    local s12 = vm.getEntitlement("tm12", "terms_prov")
    vm.setAutoRenew("tm12", "terms_prov", true, s12.entitlement.revision, s12.plan.revision, p12.orderId)
    S.modData().entitlements.plans.TestVM.terms_prov.values = defaults({ permanentPrice = 0 })   -- an older version's plan
    local again = vm.registerProduct({ id = "terms_prov", nameKey = "K", defaults = defaults({ rentalPrice = 999 }), instant = true })
    local l12 = E.peek("TestVM", "tm12", "terms_prov").rentals[1].lease
    ctx.setNow(l12.paidUntil + l12.G + 1000)
    tm.tick()
    local r12 = E.peek("TestVM", "tm12", "terms_prov").rentals[1] or {}
    check(pv.ok and again.ok and P.row("TestVM", "terms_prov").provisional == true and tm.codes(tm.p12) == ""
        and (r12.auto or {}).why ~= "lapsed_terms" and r12.lease ~= nil,
        "a provisional plan is no change of terms: nothing is told and no consent lapses on it")
end
do
    local SLOW = "terms_slow"                  -- a product that waits for saves (not instant)
    local reg = vm.registerProduct({ id = SLOW, nameKey = "K", defaults = defaults() })
    local vs = function(over)
        local t = {}
        for k, v in pairs(P.row("TestVM", SLOW).values) do t[k] = v end
        for k, v in pairs(over or {}) do t[k] = v end
        return t
    end
    local pn = fakePlayer("tn1")
    ctx.setOnline({ ann, bob, boss, pn })
    L.credit("tn1", "survivor", 2000, "SYSTEM_MINT", { requestId = "ent-tn1", reasonCode = "t" })
    vm.purchase("tn1", vm.quote("tn1", SLOW, "rental").quote.id)
    confirmAll()                               -- the payment is saved: the period starts
    confirmAll()                               -- the activation is saved
    local s = vm.getEntitlement("tn1", SLOW)
    vm.setAutoRenew("tn1", SLOW, true, s.entitlement.revision, s.plan.revision, rent1(s.entitlement).id)
    confirmAll()                               -- the consent is saved
    ctx.clearSent()
    vm.setPlan(SLOW, vs({ autoRenewAllowed = false }))
    tm.tick()
    local snap = proofSnapshot()
    proofRestartFrom(snap)
    tm.tick()
    local savedTold = snap.entitlements.rows.TestVM.tn1[SLOW].rentals[1].lease.told
    check(reg.ok and savedTold == 1 and tm.codes(pn) == "paused_off,paused_off" and rent1(E.peek("TestVM", "tn1", SLOW)).lease.told == 1,
        "the stage told is in the world save; a restart is a new login for everyone, told the stage once more, not a new stage")
    ctx.setOnline({ ann, bob, boss })
    local ln = rent1(E.peek("TestVM", "tn1", SLOW)).lease
    ctx.setNow(ln.paidUntil + ln.G + 1000)
    tm.tick()
    local offLine = offLinesOf("tn1")          -- the journal drops lines once their state is saved
    confirmAll()                               -- the off consent is saved
    tm.tick()
    local row = E.peek("TestVM", "tn1", SLOW)
    local kept = #row.rentals == 0 and ((row.ends or {})[1] or {}).code == "ended_off" and (row.notice or {}).error == "autorenew_not_allowed"
    vm.setPlan(SLOW, vs({ autoRenewAllowed = true }))   -- back on before its owner logs in
    ctx.setOnline({ ann, bob, boss, pn })
    tm.tick()
    tm.tick()
    check(kept and offLine == 1 and tm.codes(pn) == "paused_off,paused_off,ended_off"
        and #E.peek("TestVM", "tn1", SLOW).rentals == 0,
        "a saved consent the plan stopped lapses with autorenew_not_allowed and the rental leaves; its offline owner hears ended as stopped by the server even after the plan is back")
    L.credit("tn2", "survivor", 2000, "SYSTEM_MINT", { requestId = "ent-tn2", reasonCode = "t" })
    vm.purchase("tn2", vm.quote("tn2", SLOW, "rental").quote.id)
    confirmAll()
    confirmAll()
    local s2 = vm.getEntitlement("tn2", SLOW)
    vm.setAutoRenew("tn2", SLOW, true, s2.entitlement.revision, s2.plan.revision, rent1(s2.entitlement).id)
    vm.setPlan(SLOW, vs({ rentalPrice = vs().rentalPrice + 5 }))   -- the consent is not saved yet
    local l2 = rent1(E.peek("TestVM", "tn2", SLOW)).lease
    ctx.setNow(l2.paidUntil + l2.G + 1000)
    tm.tick()
    local a2 = rent1(E.peek("TestVM", "tn2", SLOW)).auto
    check(a2.on == false and a2.why == "lapsed_terms",
        "a consent not proven saved yet lapses at the end of grace all the same")
    L.credit("tn3", "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-tn3", reasonCode = "t" })
    vm.purchase("tn3", vm.quote("tn3", SLOW, "rental").quote.id)
    confirmAll()
    confirmAll()
    local s3 = vm.getEntitlement("tn3", SLOW)
    vm.setAutoRenew("tn3", SLOW, true, s3.entitlement.revision, s3.plan.revision, rent1(s3.entitlement).id)
    confirmAll()
    local l3 = rent1(E.peek("TestVM", "tn3", SLOW)).lease
    ctx.setNow(l3.paidUntil + 1000)
    tm.tick()                                  -- the renewal is paid; its period waits for the save
    local renewing = rent1(E.peek("TestVM", "tn3", SLOW)).pend ~= nil
    local snap3 = proofSnapshot()              -- the last world save: payment in, next period not
    confirmAll()                               -- the payment is saved: the next period starts
    local l4 = rent1(E.peek("TestVM", "tn3", SLOW)).lease
    vm.setPlan(SLOW, vs({ rentalPrice = vs().rentalPrice + 5 }))
    ctx.setNow(l4.paidUntil + l4.G + 1000)
    tm.tick()                                  -- that period lapses; only the journal has both
    proofRestartFrom(snap3)
    tm.tick()
    local k3 = rent1(E.peek("TestVM", "tn3", SLOW))
    confirmAll()
    tm.tick()
    local kept3 = #E.peek("TestVM", "tn3", SLOW).rentals == 0 and E.peek("TestVM", "tn3", SLOW).ends ~= nil
    local p3 = fakePlayer("tn3")
    ctx.setOnline({ ann, bob, boss, p3 })
    tm.tick()
    tm.tick()
    check(renewing and l4.paidUntil > l3.paidUntil and k3.lease.paidUntil == l4.paidUntil
        and k3.lease.lapsed == "terms_changed" and kept3 and tm.codes(p3) == "ended"
        and #E.peek("TestVM", "tn3", SLOW).rentals == 0,
        "a lapse replayed with the activation of its own period marks that period: once saved the rental leaves and its offline owner hears ended")
    L.credit("tn4", "survivor", 5000, "SYSTEM_MINT", { requestId = "ent-tn4", reasonCode = "t" })
    local o4 = vm.purchase("tn4", vm.quote("tn4", SLOW, "rental").quote.id)
    confirmAll()
    confirmAll()
    local s4 = vm.getEntitlement("tn4", SLOW)
    vm.setAutoRenew("tn4", SLOW, true, s4.entitlement.revision, s4.plan.revision, rent1(s4.entitlement).id)
    confirmAll()
    vm.setPlan(SLOW, vs({ rentalPrice = vs().rentalPrice + 5 }))
    local l5 = rent1(E.peek("TestVM", "tn4", SLOW)).lease
    ctx.setNow(l5.paidUntil + l5.G + 1000)
    tm.tick()                                  -- lapses; the off is not saved yet, so the rental stays
    local byHand = vm.purchase("tn4", vm.quote("tn4", SLOW, "rental", nil, o4.orderId).quote.id)
    confirmAll()
    confirmAll()
    tm.tick()
    local live4 = #E.peek("TestVM", "tn4", SLOW).rentals == 1
    local refund = vm.refund("tn4", SLOW, byHand.orderId, { reason = "test" })
    confirmAll()
    tm.tick()
    tm.tick()
    local p4 = fakePlayer("tn4")
    ctx.setOnline({ ann, bob, boss, p4 })
    tm.tick()
    check(byHand.ok and live4 and refund.ok and #E.peek("TestVM", "tn4", SLOW).rentals == 0 and tm.codes(p4) == "ended"
        and E.peek("TestVM", "tn4", SLOW).ends == nil,
        "a refund back to a lapsed period brings its mark back: the rental leaves and its offline owner hears ended once")
end
do
    local vals = {}
    for k, v in pairs(P.row("TestWatch", "frz_slot").values) do vals[k] = v end
    local auto = function(u, r)
        local s = fz.src.getEntitlement(u, "frz_slot")
        fz.src.setAutoRenew(u, "frz_slot", true, s.entitlement.revision, s.plan.revision, r.orderId)
    end
    auto("fz9", fz.rent("fz9"))                -- offline owners of a product that freezes while its mod is away
    auto("fz10", fz.rent("fz10"))
    fz.tick()
    vals.rentalPrice = vals.rentalPrice + 10
    fz.src.setPlan("frz_slot", vals)
    local l9 = fz.lease("fz9")
    ctx.setNow(math.max(l9.paidUntil, fz.lease("fz10").paidUntil) + l9.G + 1000)
    fz.tick()
    fz.tick()
    local owed = E.peek("TestWatch", "fz9", "frz_slot").ends ~= nil and E.peek("TestWatch", "fz10", "frz_slot").ends ~= nil
    fz.restart({})
    fz.tick(61000)                             -- frozen
    local p9 = fakePlayer("fz9")
    ctx.clearSent()
    ctx.setOnline({ ann, bob, boss, p9 })
    fz.tick()
    fz.tick()
    local heard = tm.codes(p9)
    fz.tick(E.ENDED_KEEP_MS)
    fz.tick()
    check(owed and heard == "ended" and E.peek("TestWatch", "fz9", "frz_slot").ends == nil
        and E.peek("TestWatch", "fz10", "frz_slot").ends == nil,
        "an ended notice reaches its owner and expires while the product is frozen")
    fz.register("frz_slot")
    fz.tick()
end

ctx.setOnline({})

-- Unlike client commands, offline billing cannot start with a player object.
;(function()
    local alt, main = "billing-alt", "billing-main"
    local player = fakePlayer(alt)
    ctx.store()[EC.MODDATA_KEY] = nil
    ctx.clearFiles()
    advance(61000)
    fire("OnServerStarted")
    vm.registerProduct({ id = "vehicle_slot", nameKey = "IGUI_Test_Slot", defaults = defaults(), validatePurchase = validate })
    local late, held, alias = "billing-late", "billing-held", "billing-merged"
    local function reserve(name, unknown)
        local path = EC.Identity.FILE
        local f = ctx.files()[path] or { lines = {}, opens = 0 }
        ctx.files()[path] = f
        f.lines[#f.lines + 1] = EC.jsonEncode({ v = 1, k = "reserve", name = name, at = ctx.now() })
        if unknown then S.modData().identity.merged[unknown] = { into = main } end
        EC.Identity.load()
    end
    local function release(name)
        local f = ctx.files()[EC.Identity.FILE]
        f.lines[#f.lines + 1] = EC.jsonEncode({ v = 1, k = "release", name = name, at = ctx.now(), by = "boss", reason = "verified" })
        EC.Identity.load()
    end
    local function balance() return L.getBalance(alt, "survivor").available end
    local function stored(name) return rent1(E.peek("TestVM", name or alt, "vehicle_slot")) end
    local function readSlot() return vm.getEntitlement(alt, "vehicle_slot") end
    local lease = renter(alt, 3000)
    local before = balance()
    gate.reenter = function() reserve(alt) end
    local unavailable = vm.quote(alt, "vehicle_slot", "permanent")
    check(unavailable.error == "not_ready" and not unavailable.quote and not unavailable.snapshot,
        "a reservation during validation prevents a new quote")
    release(alt)
    local order = vm.quote(alt, "vehicle_slot", "permanent").quote.id
    gate.reenter = function() reserve(alt) end
    ctx.setOnline({ player })
    local raced = vm.purchase(alt, order)
    check(raced.error == "not_ready" and not raced.snapshot and S.login(player) == nil and V.principalOf(player) == nil
        and before == 3000 - lease.plan.rentalPrice and balance() == before,
        "a side login losing its principal during validation cannot pay for the quoted slot")
    ctx.setOnline({})
    local calls = gate.calls
    ctx.clearSent()
    cmd(player, "entitlement.purchase", with({ quoteId = order }))
    local denied = vm.purchase(alt, order)
    local function consent(on)
        local s = readSlot()
        return vm.setAutoRenew(alt, "vehicle_slot", on, s.entitlement.revision, s.plan.revision, rent1(s.entitlement).id)
    end
    check(lastSent("identity.unverified") and not lastSent("entitlement.purchase") and denied.error == "not_ready"
        and not denied.snapshot and vm.quote(alt, "vehicle_slot", "permanent").error == "not_ready" and gate.calls == calls
        and consent(true).error == "not_ready" and balance() == before,
        "a blocked login reaches neither the command nor the source validator and cannot turn on renewal")
    advance(121000)
    fire("OnTickEvenPaused")
    check(vm.getOrder(alt, "vehicle_slot", order).order.status == "unsubmitted",
        "loss of eligibility does not make the unsubmitted order a declined order")

    local function setPrice(price)
        ctx.clearSent()
        vm.setPlan("vehicle_slot", planValues({ rentalPrice = price }), { expectedRevision = P.row("TestVM", "vehicle_slot").revision,
            origin = "admin", actor = "boss", reason = "billing terms" })
        advance(1000)
        fire("OnTickEvenPaused")
    end
    player.current = {}
    ctx.setOnline({player})
    setPrice(300)
    check(not lastSent("entitlement.changed") and not lastSent("entitlement.notice") and not stored().lease.told,
        "the online but blocked login gets neither an entitlement nor a notice, and the notice is still owed")
    release(alt)
    ctx.clearSent()
    advance(1000)
    fire("OnTickEvenPaused")
    local paused = lastSent("entitlement.notice")
    setPrice(lease.plan.rentalPrice)
    check(paused and paused.args.code == "paused" and lastSent("entitlement.changed") and lastSent("entitlement.notice")
        and lastSent("entitlement.notice").args.code == "resumed", "the owner hears the owed pause and the resumed terms")
    ctx.setOnline({})
    reserve(alt)
    local until1 = stored().lease.paidUntil
    ctx.setNow(until1 + 1000)
    fire("OnTickEvenPaused")
    check(balance() == before and not stored().pend and rent1(readSlot().entitlement).autoRenewState == "paused_system",
        "a saved consent pauses without a charge when the owner loses access")
    release(alt)
    advance(61000)
    fire("OnTickEvenPaused")
    confirmAll()
    confirmAll()
    ctx.setOnline({ player })
    check(balance() == before - lease.plan.rentalPrice and V.principalOf(player) == alt and stored().lease.paidUntil == until1 + 7 * DAY
        and not E.peek("TestVM", main, "vehicle_slot"),
        "restoring access in grace extends the original rental once without moving the slot to the primary")
    ctx.setOnline({})
    reserve(alt)
    check(consent(false).ok, "the server can still stop future payments for a blocked login")
    local last = stored().lease.last
    local function refund() return vm.refund(alt, "vehicle_slot", last, { reason = "return last period" }) end
    check(refund().ok and refund().duplicate and balance() == before and stored().lease.paidUntil == until1 and not stored().auto.on,
        "a refund while blocked restores the previous period once and does not rearm consent")

    renter(late, 3000)
    renter(held, 3000)
    local function funds(name) return L.getBalance(name, "survivor").available end
    reserve(late, held)
    local paidSave = proofSnapshot()
    ctx.setNow(stored(held).lease.paidUntil + stored(held).lease.G)
    fire("OnTickEvenPaused")
    check(not stored(late).auto.on and stored(late).auto.why == "lapsed_account" and offLinesOf(late) == 1
        and funds(late) == before and stored(held).auto.on and offLinesOf(held) == 0 and funds(held) == before,
        "grace ends consent only on definite refusal, not an incomplete legacy route")
    proofRestartFrom(paidSave)
    release(late)
    advance(21 * DAY)
    confirmAll()
    confirmAll()
    check(not stored(late).lease and funds(late) == before and stored(held).auto.on and funds(held) == before,
        "replaying the off line removes the expired rental without charging after access returns")
    S.modData().identity.merged[held] = nil
    EC.Identity.load()
    advance(61000)
    fire("OnTickEvenPaused")
    confirmAll()
    confirmAll()
    check(funds(held) == before - lease.plan.rentalPrice and stored(held).lease.cycle == 2 and funds(late) == before,
        "only the unlocked active consent resumes after three missed cycles, without back charges")

    local md, id = S.modData(), S.newId()
    md.identity.merged[alias] = { into = main, epoch = md.meta.epoch, seq = md.meta.seq, at = ctx.now(), mergeId = id }
    EC.Identity.load()
    local merged = fakePlayer(alias)
    ctx.setOnline({ merged })
    renter(alias, 3000)
    check(S.login(merged) == alias and V.principalOf(merged) == main and funds(main) == before
        and vm.getEntitlement(alias, "vehicle_slot").entitlement.usable == 1 and not E.peek("TestVM", main, "vehicle_slot"),
        "a merged login still holds its own slot but pays from the primary wallet")
    ctx.setOnline({})
    reserve(main)
    ctx.setNow(stored(alias).lease.paidUntil + 1000)
    fire("OnTickEvenPaused")
    check(funds(main) == before and vm.quote(alias, "vehicle_slot", "permanent").error == "not_ready",
        "the wallet owner must also be available to charge a merged login")
    release(main)
    advance(61000)
    fire("OnTickEvenPaused")
    confirmAll()
    confirmAll()
    check(funds(main) == before - lease.plan.rentalPrice and stored(alias).lease.cycle == 2
        and not E.peek("TestVM", main, "vehicle_slot"), "eligible alias renews against the primary, never a slot in its name")
end)()

-- A fresh scheduler must not debit saved consents from a previous version's registration.
;(function()
    ctx.store()[EC.MODDATA_KEY] = nil
    ctx.clearFiles()
    ctx.setOnline({})
    advance(61000)
    fire("OnServerStarted")
    local function boot()
        local init, ticks = {}, {}
        local server = setmetatable({ handlers = {}, onInit = function(f) init[#init + 1] = f end,
            addTick = function(f) ticks[#ticks + 1] = f end, watchFile = function() end }, { __index = S })
        local ec = setmetatable({ Server = server, Integration = {}, EntitlementPlans = {}, Entitlements = {} }, { __index = EC })
        local env = setmetatable({ MinidoracatEconomy = ec }, { __index = _G })
        for _, name in ipairs({ "ECIntegration", "ECEntitlementPlans", "ECEntitlements" }) do
            assert(loadfile(ctx.media .. "/server/MinidoracatEconomy/" .. name .. ".lua", "t", env))()
        end
        for _, f in ipairs(init) do f(S.modData()) end
        return ec, function(ms)
            marker(S.modData().meta.seq)
            advance(ms or 1000)
            for _, f in ipairs(ticks) do f() end
        end
    end
    local ec, tick = boot()
    local function register(id)
        return assert(ec.v1.registerSource({ modId = id, currencies = { "survivor" }, reasonCodes = REASONS }))
    end
    local ready, calls = true, 0
    local function product(handle)
        assert(handle.registerProduct({ id = "slot", nameKey = "K", defaults = defaults(), validatePurchase = function()
            calls = calls + 1
            return ready, "not_ready"
        end }).ok)
    end
    local ids = { "TestSafe", "TestVM", "TestWatch" }
    for _, id in ipairs(ids) do
        local src = register(id)
        product(src)
        assert(L.credit(id, "survivor", 1000, "SYSTEM_MINT", { requestId = "mixed-" .. id, reasonCode = "test" }).ok)
        local order = src.purchase(id, src.quote(id, "slot", "rental").quote.id)
        assert(order.ok)
        tick(); tick()
        local s = src.getEntitlement(id, "slot")
        assert(src.setAutoRenew(id, "slot", true, s.entitlement.revision, s.plan.revision, order.orderId).ok)
        tick()
    end
    local function untouched(id)
        local row = ec.Entitlements.peek(id, id, "slot")
        return row.rentals[1].auto.on and #row.orders == 1 and L.getBalance(id, "survivor").available == 750
    end
    -- Use the same saved rows, but none of the first process's source or product handles.
    ec, tick = boot()
    ready, calls = false, 0
    tick(7 * DAY + 1000)
    local retry, handles = ec.Entitlements.SYSTEM_RETRY_MS, {}
    for _, id in ipairs(ids) do
        check(not ec.Integration.source(id) and untouched(id), id .. ": no live source, no new payment on the due date")
        handles[id] = register(id)
    end
    tick(retry)
    for _, id in ipairs(ids) do
        check(not ec.EntitlementPlans.product(id, "slot") and untouched(id), id .. ": a saved plan alone cannot renew")
        product(handles[id])
    end
    tick(retry)
    for _, id in ipairs(ids) do
        check(calls == #ids and untouched(id), id .. ": validation not_ready leaves the saved consent unpaid")
    end
    ready = true
    tick(retry); tick(); tick()
    for _, id in ipairs(ids) do
        local row = ec.Entitlements.peek(id, id, "slot")
        check(row.rentals[1].lease.cycle == 2 and #row.orders == 2 and L.getBalance(id, "survivor").available == 500,
            id .. ": recovery during grace charges one 250 renewal, not one per attempt")
    end
end)()
