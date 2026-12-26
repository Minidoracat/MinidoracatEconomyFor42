--[[
Client entitlement transport (ECEntitlementClient.lua) against fake PZ globals, loading the real
MOD file. Standard Lua 5.x, run from the repo root:

    lua scripts/test_entitlement_client.lua

What it pins is what a consumer mod (VehicleManager) relies on: one request in flight per
command and the server's 500 ms window respected (counted from the previous reply or timeout,
here and in the read gate ECReadGate), every caller's callback kept, stale replies
never overwriting a newer snapshot, a timeout reported as unknown without a re-send (keeping the
quote / order identity), a late answer updating the cache without a second callback, public
refresh signals, cached balances following the wallet's pushes and reads (as a new envelope
table), the one shared reading of an order lookup (instant products included), rental
ids checked locally and carried on quote / auto-renew, an error code never reaching the screen,
and the admin integration page: order content / status / auto-renew reason / rental line /
refund dialog / settings file problem wording, the order list's pages and player filter, and a
refund sent once with its reason. Also the buy-order page's words and arithmetic
(ECPanelWantedText): fee and tax rounding, condition / option / held / status wording, and every
refusal read as a sentence, never as its code; the per-write gates (a frozen account may still
cancel), the unknown policy, the localized search types, the own-order count and the dialog
height bound; and the page's state machine (ECPanelWanted with its controls replaced): no create
before the policy is read, a frozen cancel, a bare refusal of the read in flight, the types sent
with a keyword, another order's candidates dropped, and the empty record's button. Last, the admin
window's sources shortcut (ECAdminWindow openSources): its refusals and the source it picks.
]]

local MEDIA = os.getenv("EC_LUA_ROOT") or "MOD/MinidoracatEconomyFor42/Contents/mods/MinidoracatEconomyFor42/42/media/lua"
package.path = MEDIA .. "/shared/?.lua;" .. MEDIA .. "/client/?.lua;" .. package.path

local nowMs = 5000000
local sent = {}
local ticks = {}
local gameStart = {}
local failures, checks = 0, 0

local function check(cond, label)
    checks = checks + 1
    if not cond then
        failures = failures + 1
        io.stderr:write("FAIL: " .. label .. "\n")
    end
end

function getTimestampMs() return nowMs end
function getPlayer() return { name = "tester" } end
function sendClientCommand(_, module, command, args)
    sent[#sent + 1] = { module = module, command = command, args = args }
end
function getText(key, ...)
    local out = key
    for i = 1, select("#", ...) do out = out .. "|" .. tostring(select(i, ...)) end
    return out
end
-- keys this client "has": a value is formatted like getText (arguments appended)
local known = { ["IGUI_MinidoracatEconomy_Ent_State_active"] = "Active" }
function getTextOrNull(key, ...)
    if known[key] == nil then return nil end
    return getText(known[key], ...)
end

Events = {
    OnTick = {
        Add = function(fn) ticks[#ticks + 1] = fn end,
        Remove = function(fn)
            for i = #ticks, 1, -1 do if ticks[i] == fn then table.remove(ticks, i) end end
        end,
    },
    OnGameStart = { Add = function(fn) gameStart[#gameStart + 1] = fn end },
}

local counter = 0
local walletListeners, identityListeners = {}, {}
MinidoracatEconomy = {
    COMMAND_MODULE = "MinidoracatEconomy",
    now = function() return nowMs end,
    log = function() end,
    Client = {
        handlers = {},
        ReadGate = { MIN_MS = 650 },
        currencyName = function(id) return "cur:" .. tostring(id) end,
        newRequestId = function()
            counter = counter + 1
            return "r" .. counter
        end,
        onWallet = function(fn) walletListeners[#walletListeners + 1] = fn end,
        onIdentity = function(fn) identityListeners[#identityListeners + 1] = fn end,
    },
}

dofile(MEDIA .. "/client/MinidoracatEconomy/ECEntitlementClient.lua")
local C = MinidoracatEconomy.Client
local E = C.Entitlements

local function tick(ms)
    nowMs = nowMs + (ms or 0)
    local list = {}
    for i, fn in ipairs(ticks) do list[i] = fn end
    for _, fn in ipairs(list) do fn() end
end

local function reply(command, args) C.handlers[command](args) end
local function wallet(kind, args) for _, fn in ipairs(walletListeners) do fn(kind, args) end end

local function envelope(rev, planRev, extra)
    local env = { ok = true, sourceMod = "MinidoracatVehicleManagerFor42", productId = "claim_slot",
        entitlement = { revision = rev, usable = rev }, plan = { revision = planRev or 1 } }
    for k, v in pairs(extra or {}) do env[k] = v end
    return env
end

local SRC, PROD = "MinidoracatVehicleManagerFor42", "claim_slot"

-- ---------- local refusals send nothing ----------
;(function()
    local id, why = E.quote(SRC, "Bad-Id", "permanent", 1, function() end)
    check(id == nil and why == "invalid_args", "invalid product id refused locally")
    id, why = E.quote(SRC, PROD, "lifetime", 1, function() end)
    check(id == nil and why == "invalid_args", "unknown kind refused locally")
    id, why = E.quote(SRC, PROD, "rental", 1, function() end, "")
    check(id == nil and why == "invalid_args", "empty rental id refused locally")
    id, why = E.quote(SRC, PROD, "rental", 1, function() end, 42)
    check(id == nil and why == "invalid_args", "non-string rental id refused locally")
    id, why = E.quote(SRC, PROD, "rental", 1, function() end, "bad\1id")
    check(id == nil and why == "invalid_args", "rental id with a control character refused locally")
    id, why = E.quote(SRC, PROD, "permanent", 1, function() end, "r-1")
    check(id == nil and why == "invalid_args", "a permanent quote cannot name a rental")
    id, why = E.setAutoRenew(SRC, PROD, true, 1, 1, function() end)
    check(id == nil and why == "invalid_args", "auto-renew without a rental refused locally")
    id, why = E.setAutoRenew(SRC, PROD, true, 1, 1, function() end, string.rep("x", 97))
    check(id == nil and why == "invalid_args", "over-long rental id refused locally")
    local badPeriods = true
    for _, k in ipairs({ 0, E.RENTAL_PERIODS_MAX + 1, 1.5, "3" }) do
        id, why = E.quote(SRC, PROD, "rental", nil, function() end, nil, k)
        if id ~= nil or why ~= "invalid_args" then badPeriods = false end
    end
    check(badPeriods and E.RENTAL_PERIODS_MAX == 365, "periods outside 1..365 or not a whole number refused locally")
    id, why = E.quote(SRC, PROD, "permanent", 1, function() end, nil, 2)
    check(id == nil and why == "invalid_args", "a permanent quote cannot pay periods")
    check(#sent == 0, "nothing sent for refused arguments")
end)()

-- ---------- one in flight per command, the 500 ms window respected, every callback kept ----------
local changed = {}
E.onChanged(function(env) changed[#changed + 1] = env end)

;(function()
    local gotA, gotA2, gotB = {}, {}, {}
    local idA = E.requestState(SRC, PROD, function(r) gotA[#gotA + 1] = r end)
    local idB = E.requestState(SRC, "other_slot", function(r) gotB[#gotB + 1] = r end)
    local idA2 = E.requestState(SRC, "other_slot", function(r) gotA2[#gotA2 + 1] = r end)
    check(#sent == 1 and sent[1].command == "entitlement.state" and sent[1].args.requestId == idA,
        "first read leaves at once, the second waits for the lane")
    check(idA2 == idB, "a queued read for the same product answers both callers")
    reply("entitlement.state", envelope(3, 1, { requestId = idA }))
    check(#gotA == 1 and gotA[1].entitlement.revision == 3, "caller A got its reply")
    check(E.getState(SRC, PROD).entitlement.revision == 3, "reply cached")
    check(#changed == 1, "onChanged fired for the adopted snapshot")
    tick(100)
    check(#sent == 1, "no second command inside the server window")
    tick(600)
    check(#sent == 2 and sent[2].args.productId == "other_slot", "queued read goes after 650 ms")
    local other = envelope(1, 1, { requestId = sent[2].args.requestId })
    other.productId = "other_slot"
    reply("entitlement.state", other)
    check(#gotB == 1 and #gotA2 == 1, "both callers of the shared read answered exactly once")
end)()

-- ---------- the window is counted from the reply (or the timeout), never from the send ----------
-- A stalled server handles a request late; a queued request sent the moment that late reply lands
-- would reach the server inside its 500 ms window and be dropped without an answer.
;(function()
    tick(700)
    local base = #sent
    local idA = E.requestState(SRC, PROD)
    local idB = E.requestState(SRC, "other_slot")
    check(#sent == base + 1 and sent[#sent].args.requestId == idA, "late reply: the first read leaves, the second waits")
    tick(2000)
    check(#sent == base + 1, "late reply: nothing more while the first is unanswered")
    reply("entitlement.state", envelope(3, 1, { requestId = idA }))
    tick(0)
    check(#sent == base + 1, "late reply: the queued read does not leave when a late reply lands")
    tick(649)
    check(#sent == base + 1, "late reply: still held 649 ms after the reply")
    tick(1)
    check(#sent == base + 2 and sent[#sent].args.requestId == idB, "late reply: the queued read leaves 650 ms after it")
    local idC = E.requestState(SRC, PROD)
    tick(10001)
    check(#sent == base + 2, "timeout: the queued read does not leave when the lane times out")
    tick(649)
    check(#sent == base + 2, "timeout: still held 649 ms after the timeout")
    tick(1)
    check(#sent == base + 3 and sent[#sent].args.requestId == idC, "timeout: the queued read leaves 650 ms after it")
    reply("entitlement.state", envelope(3, 1, { requestId = idC }))
end)()

;(function()
    local saved = C.ReadGate
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECReadGate.lua")
    local G = C.ReadGate
    C.ReadGate = saved
    local ids = {}
    local gate = G.create(function(_, rid) ids[#ids + 1] = rid end)
    gate:want("a", true)
    gate:want("b", true)
    nowMs = nowMs + 2000
    gate:pump(true)
    check(#ids == 1, "read gate: one read in flight, the newer wish waits")
    gate:accept({ requestId = ids[1] }, nil)
    gate:pump(true)
    check(#ids == 1, "read gate: the owed read does not leave when a late reply lands")
    nowMs = nowMs + 649
    gate:pump(true)
    check(#ids == 1, "read gate: still held 649 ms after the reply")
    nowMs = nowMs + 1
    gate:pump(true)
    check(#ids == 2, "read gate: the owed read leaves 650 ms after the reply")
    gate:want("c", true)
    nowMs = nowMs + 8001
    gate:pump(true)
    check(#ids == 2 and gate:expired(), "read gate: a timeout frees the gate without sending at once")
    nowMs = nowMs + 649
    gate:pump(true)
    check(#ids == 2, "read gate: still held 649 ms after the timeout")
    nowMs = nowMs + 1
    gate:pump(true)
    check(#ids == 3, "read gate: the owed read leaves 650 ms after the timeout")
end)()

-- ---------- stale and reordered replies never overwrite ----------
;(function()
    reply("entitlement.changed", envelope(5, 1))
    check(E.getState(SRC, PROD).entitlement.revision == 5, "owner push adopted")
    local before = #changed
    tick(700)
    local cbs = 0
    local id = E.requestState(SRC, PROD, function() cbs = cbs + 1 end)
    reply("entitlement.state", envelope(4, 1, { requestId = id }))
    check(cbs == 1, "stale reply still answers its caller")
    check(E.getState(SRC, PROD).entitlement.revision == 5, "older revision does not overwrite the cache")
    check(#changed == before, "no onChanged for a stale snapshot")
    reply("entitlement.changed", envelope(5, 2))
    check(E.getState(SRC, PROD).plan.revision == 2, "same entitlement, newer plan revision adopted")
end)()

-- ---------- quote identity survives a purchase timeout; nothing is re-sent ----------
;(function()
    tick(700)
    local quoteId
    E.quote(SRC, PROD, "rental", 1, function(r) quoteId = r.ok and r.quote.id end)
    local q = sent[#sent]
    reply("entitlement.quote", { ok = true, requestId = q.args.requestId,
        quote = { id = "q-77", orderId = "q-77", kind = "rental", quantity = 1, amount = 250 },
        snapshot = envelope(6, 2) })
    check(quoteId == "q-77", "quote reply delivered")
    tick(700)
    local results = {}
    local pid = E.purchase(SRC, "q-77", function(r) results[#results + 1] = r end)
    local count = #sent
    check(sent[count].command == "entitlement.purchase" and sent[count].args.quoteId == "q-77"
        and sent[count].args.productId == nil, "purchase wire carries only sourceMod and quoteId")
    local again, why = E.purchase(SRC, "q-77", function() end)
    check(again == nil and why == "pending", "same quote refused while its purchase is open")
    tick(10001)
    check(#results == 1 and results[1].ok == false and results[1].error == "timeout"
        and results[1].unknown == true, "timeout reported as unknown")
    check(results[1].quoteId == "q-77" and results[1].orderId == "q-77" and results[1].productId == PROD
        and results[1].requestId == pid, "timeout keeps quote, order and product identity")
    tick(10001)
    check(#sent == count, "timed-out purchase is never re-sent")
    -- the late answer: the cache takes its snapshot, the callback is not called again
    reply("entitlement.purchase", { ok = true, requestId = pid, orderId = "q-77", snapshot = envelope(7, 2) })
    check(#results == 1, "late answer does not call the callback twice")
    check(E.getState(SRC, PROD).entitlement.revision == 7, "late answer's snapshot adopted")
end)()

-- ---------- public refresh signal re-reads only what this client holds ----------
;(function()
    tick(700)
    local count = #sent
    reply("entitlement.changed", { sourceMod = "SomeOtherMod" })
    check(#sent == count, "refresh for another source sends nothing")
    reply("entitlement.changed", { sourceMod = SRC, productId = PROD })
    check(#sent == count + 1 and sent[#sent].command == "entitlement.state"
        and sent[#sent].args.productId == PROD, "refresh signal re-reads the held product")
    check(E.getState(SRC, PROD).entitlement.revision == 7, "a signal is not a snapshot")
    reply("entitlement.state", envelope(7, 2, { requestId = sent[#sent].args.requestId }))
end)()

-- ---------- the one reading of an order lookup ----------
;(function()
    local paid = { status = "paid", paid = true, durable = { status = "confirmed" } }
    check(E.orderOutcome({ ok = true, known = true, order = paid }) == "paid", "confirmed paid order")
    check(E.orderOutcome({ ok = true, known = true, order = { status = "paid", paid = true,
        durable = { status = "pending" } } }) == "processing", "paid but unsaved stays locked")
    check(E.orderOutcome({ ok = true, known = true, instant = true, order = { status = "paid", paid = true,
        durable = { status = "pending" } } }) == "paid", "an instant paid order is paid without a save")
    check(E.orderOutcome({ ok = true, known = true, instant = true, order = { status = "refunded", paid = true } })
        == "refunded", "an instant refund is refunded without a save")
    check(E.orderOutcome({ ok = true, known = true, instant = true, order = { status = "declined", paid = false,
        final = true } }) == "not_paid", "instant does not turn a proven unpaid order into paid")
    check(E.orderOutcome({ ok = true, known = true, order = { status = "paid", paid = true, instant = true,
        durable = { status = "pending" } } }) == "processing", "only the reply's instant flag skips the save wait")
    check(E.orderOutcome({ ok = true, known = true, order = { status = "declined", paid = false, final = true,
        durable = { status = "confirmed" } } }) == "not_paid", "proven unpaid")
    check(E.orderOutcome({ ok = true, known = false, quoteState = "active",
        order = { durable = { status = "unknown" } } }) == "unknown", "known = false is never unpaid")
    check(E.orderOutcome({ ok = false, error = "timeout", unknown = true }) == "unknown", "timeout is unknown")
end)()

-- ---------- account revocation finishes accepted work, but never adopts late replies ----------
;(function()
    tick(700)
    local qid = E.quote(SRC, PROD, "rental", 1)
    reply("entitlement.quote", { ok = true, requestId = qid, quote = { id = "q-lock", orderId = "paid-or-not" } })
    local got = {}
    local function collect(r) got[#got + 1] = r end
    local buy = E.purchase(SRC, "q-lock", collect)
    local first = E.requestState(SRC, PROD, collect)
    local queued = E.requestState(SRC, PROD, collect)
    local before = #sent
    C.identityUnverified = true
    for _, fn in ipairs(identityListeners) do fn("unverified") end
    local byId = {}
    for _, r in ipairs(got) do byId[r.requestId] = r end
    local charge = byId[buy]
    check(charge and charge.unknown and charge.quoteId == "q-lock" and charge.orderId == "paid-or-not"
        and byId[first].unknown and byId[queued].error == "not_ready" and not byId[queued].unknown,
        "revocation distinguishes an unresolved payment and a queued read that was never sent")
    reply("entitlement.changed", envelope(8, 1))
    check(E.getState(SRC, PROD) == nil and E.requestState(SRC, PROD) == nil,
        "a revoked account cannot populate the cache or send another read")
    C.identityUnverified = false
    reply("entitlement.purchase", envelope(9, 1, { requestId = buy }))
    reply("entitlement.state", envelope(9, 1, { requestId = first }))
    tick(11000)
    check(#got == 3 and #sent == before and E.getState(SRC, PROD) == nil,
        "old replies and timeouts cannot refill or repeat a revoked callback")
    reply("entitlement.changed", envelope(8, 1))
    check(E.getState(SRC, PROD) ~= nil, "entitlement state can be learned again")
    for _, fn in ipairs(gameStart) do fn() end
    check(E.getState(SRC, PROD) == nil, "session reset drops the cache")
end)()

-- ---------- every still-valid quote retains the identity needed after a purchase timeout ----------
;(function()
    for i = 1, 33 do
        tick(650)
        local id = E.quote(SRC, "product_" .. i, "permanent", 1)
        reply("entitlement.quote", { ok = true, requestId = id,
            quote = { id = "active-quote-" .. i, orderId = "active-order-" .. i } })
    end
    local result
    E.purchase(SRC, "active-quote-1", function(r) result = r end)
    tick(10001)
    check(result and result.unknown == true and result.productId == "product_1"
        and result.orderId == "active-order-1", "33 valid quotes retain the first purchase's timeout identity")
end)()

-- ---------- equal quote ids from different sources keep separate purchase identities ----------
;(function()
    local sources = { "FirstConsumer", "SecondConsumer" }
    for i, source in ipairs(sources) do
        tick(700)
        local id = E.quote(source, PROD, "permanent", 1)
        reply("entitlement.quote", { ok = true, requestId = id,
            quote = { id = "shared-quote", orderId = "order-" .. i } })
    end
    local results = {}
    local first = E.purchase(sources[1], "shared-quote", function(r) results[1] = r end)
    local second = E.purchase(sources[2], "shared-quote", function(r) results[2] = r end)
    check(first ~= nil and second ~= nil, "equal quote ids from different sources do not share pending writes")
    tick(10001)
    tick(650)
    tick(10001)
    check(results[1] and results[1].orderId == "order-1" and results[1].sourceMod == sources[1],
        "first source timeout retains its own quote identity")
    check(results[2] and results[2].orderId == "order-2" and results[2].sourceMod == sources[2],
        "second source timeout retains its own quote identity")
    reply("entitlement.order", { requestId = first, snapshot = envelope(90, 1) })
    check(E.getState(SRC, PROD) == nil, "another command cannot consume a late purchase identity")
    reply("entitlement.purchase", { requestId = first, snapshot = envelope(9, 1) })
    check(E.getState(SRC, PROD).entitlement.revision == 9, "correct command can still adopt the late purchase")
end)()

-- ---------- rental ids reach the wire; one consent write per product ----------
;(function()
    tick(10001)
    tick(700)
    E.quote(SRC, PROD, "rental", 2, nil)
    local newRental = sent[#sent]
    check(newRental.command == "entitlement.quote" and newRental.args.kind == "rental"
        and newRental.args.quantity == 2 and newRental.args.rental == nil, "a new rental quote names no rental")
    reply("entitlement.quote", { ok = false, error = "limit_reached", requestId = newRental.args.requestId })
    tick(700)
    E.quote(SRC, PROD, "rental", nil, nil, "1:42")
    local renew = sent[#sent]
    check(renew.args.rental == "1:42" and renew.args.quantity == nil and renew.args.requestId ~= newRental.args.requestId,
        "a renewal quote carries its rental id")
    reply("entitlement.quote", { ok = false, error = "rental_unknown", requestId = renew.args.requestId })
    tick(700)
    E.quote(SRC, PROD, "rental", nil, nil, "1:42", 30)
    local multi = sent[#sent]
    check(multi.args.rental == "1:42" and multi.args.periods == 30 and newRental.args.periods == nil,
        "a quote carries its periods on the wire; one without them sends none")
    reply("entitlement.quote", { ok = false, error = "rental_unknown", requestId = multi.args.requestId })
    local results = {}
    local id = E.setAutoRenew(SRC, PROD, true, 9, 1, function(r) results[#results + 1] = r end, "1:42")
    local consent = sent[#sent]
    check(consent.command == "entitlement.autoRenew" and consent.args.rental == "1:42"
        and consent.args.expectedRevision == 9 and consent.args.termsRevision == 1 and consent.args.requestId == id,
        "auto-renew consent carries its rental id")
    local again, why = E.setAutoRenew(SRC, PROD, false, 9, 1, function() end, "1:43")
    check(again == nil and why == "pending", "a second rental's consent waits for the product's open write")
    tick(10001)
    check(#results == 1 and results[1].unknown == true and results[1].rental == "1:42",
        "a consent timeout keeps its rental id")
end)()

-- ---------- the wallet's list: one read, every envelope cached, refusals keep the old list ----------
;(function()
    tick(10001)
    tick(700)
    local got, late, pushes = {}, {}, 0
    E.onPush(function() pushes = pushes + 1 end)
    check(E.getList() == nil, "no list before the first read")
    local id = E.requestList(function(r) got[#got + 1] = r end)
    local first = sent[#sent]
    local id2 = E.requestList(function(r) late[#late + 1] = r end)
    local id3 = E.requestList(function(r) late[#late + 1] = r end)
    check(first.command == "entitlement.list" and first.args.requestId == id and first.args.sourceMod == nil
        and id2 ~= id and id3 == id2 and sent[#sent] == first,
        "a list read names nobody's product; a second waits for the lane and a third shares it")
    reply("entitlement.list", { ok = true, requestId = id, more = true, entries = {
        envelope(20, 3), envelope(3, 1, { productId = "other_slot" }), { ok = false, error = "unknown_source" } } })
    local list, err = E.getList()
    check(#got == 1 and err == nil and list ~= nil and #list.entries == 2 and list.more == true
        and list.entries[1].entitlement.revision == 20 and list.entries[2].productId == "other_slot"
        and E.getState(SRC, "other_slot").entitlement.revision == 3,
        "every envelope of a list is cached and the list keeps the server's order")
    reply("entitlement.changed", envelope(21, 3))
    check(pushes == 1 and E.getList().entries[1].entitlement.revision == 21,
        "a push is announced and the list shows the newest copy of that product")
    tick(700)
    check(sent[#sent].command == "entitlement.list" and sent[#sent].args.requestId == id2, "the queued read leaves next")
    reply("entitlement.list", { ok = false, error = "not_ready", requestId = id2 })
    list, err = E.getList()
    check(#late == 2 and late[1].error == "not_ready" and err == "not_ready" and list ~= nil and #list.entries == 2,
        "a refused read answers both callers and keeps the last list beside the error")
    tick(700)
    local timedOut = {}
    local id4 = E.requestList(function(r) timedOut[#timedOut + 1] = r end)
    tick(10001)
    check(#timedOut == 1 and timedOut[1].unknown == true and select(2, E.getList()) == "timeout",
        "an unanswered read is a timeout")
    reply("entitlement.list", { ok = true, requestId = id4, entries = { envelope(19, 3) } })
    list, err = E.getList()
    check(#timedOut == 1 and err == nil and #list.entries == 1 and list.more == false
        and list.entries[1].entitlement.revision == 21,
        "a late list still lands without a second callback, and an older envelope never replaces a newer one")
    -- two older reads time out, a newer one lands; the older ones answering late (a success with
    -- fewer products, a refusal) change neither the members, `more` nor the error
    tick(700)
    local a1 = E.requestList()
    tick(10001)
    tick(650)
    local a2 = E.requestList()
    tick(10001)
    tick(650)
    local b = E.requestList()
    reply("entitlement.list", { ok = true, requestId = b, more = true, entries = {
        envelope(21, 3), envelope(4, 1, { productId = "other_slot" }), envelope(1, 1, { productId = "third_slot" }) } })
    reply("entitlement.list", { ok = true, requestId = a1, entries = { envelope(19, 3) } })
    reply("entitlement.list", { ok = false, error = "not_ready", requestId = a2 })
    list, err = E.getList()
    check(a1 ~= nil and a2 ~= nil and b ~= nil and err == nil and list ~= nil and #list.entries == 3
        and list.more == true and list.entries[3].productId == "third_slot",
        "an older read answering late, as a list or a refusal, never replaces the newer list or adds an error")
    for _, fn in ipairs(gameStart) do fn() end
    list, err = E.getList()
    check(list == nil and err == nil, "a new world forgets the list and its error")
end)()

-- ---------- the balances a cached envelope carries follow the wallet's pushes and reads ----------
;(function()
    for _, fn in ipairs(gameStart) do fn() end
    local function money(available, rev) return { available = available, reserved = 0, rev = rev } end
    reply("entitlement.changed", envelope(1, 1, { balances = { survivor = money(40, 7) } }))
    reply("entitlement.changed", envelope(1, 1, { productId = "other_slot",
        balances = { survivor = money(40, 7), cat = money(5, 2) } }))
    reply("entitlement.changed", envelope(1, 1, { productId = "free_slot" }))
    local before, first, other, free = #changed, E.getState(SRC, PROD), E.getState(SRC, "other_slot"),
        E.getState(SRC, "free_slot")
    wallet("changed", { balances = { survivor = money(500, 8), cat = money(5, 2), dog = money(9, 1) }, kind = "checkin" })
    local now, now2 = E.getState(SRC, PROD), E.getState(SRC, "other_slot")
    check(now ~= first and now.balances.survivor.available == 500 and now.balances.survivor.rev == 8
        and now.entitlement == first.entitlement and now.plan == first.plan,
        "a wallet push puts the new balance in the cached envelope")
    check(first.balances.survivor.available == 40,
        "the envelope a page already holds is not changed in place: getState answers a new table")
    check(now2 ~= other and now2.balances.survivor.available == 500 and now2.balances.cat == other.balances.cat
        and now.balances.dog == nil and now2.balances.dog == nil,
        "every cached product with that currency follows; a currency the envelope does not carry is not added")
    check(E.getState(SRC, "free_slot") == free, "an envelope without balances is left alone")
    check(#changed == before + 2, "onChanged fires once for each envelope that changed")
    wallet("changed", { balances = { survivor = money(500, 8) } })
    wallet("history", { entries = {} })
    check(E.getState(SRC, PROD) == now and #changed == before + 2,
        "the same balance, or a wallet message without balances, changes nothing")
    wallet("state", { balances = { survivor = money(450, 9) }, receipts = {} })
    check(E.getState(SRC, PROD).balances.survivor.available == 450 and #changed == before + 4,
        "a wallet read updates the cache like a push")
    for _, fn in ipairs(gameStart) do fn() end
end)()

-- ---------- an error code never reaches the screen ----------
;(function()
    known["IGUI_MinidoracatEconomy_Ent_Error_limit_reached"] = "LIMIT"
    check(E.errorText("limit_reached") == "LIMIT", "a known error code reads as its sentence")
    check(E.errorText("made_up_code") == "IGUI_MinidoracatEconomy_Ent_Error_unknown",
        "an error code without a sentence is shown as the unknown-error sentence, not as the code")
    known["IGUI_MinidoracatEconomy_Ent_Error_limit_reached"] = nil
end)()

-- ---------- an entitlement value the files do not know is not shown raw ----------
;(function()
    check(E.stateText("active") == "Active", "a known entitlement state reads as its word")
    check(E.stateText("made_up_state") == "IGUI_MinidoracatEconomy_Common_Unknown"
        and E.autoRenewText("weird") == "IGUI_MinidoracatEconomy_Common_Unknown",
        "an entitlement state or auto-renew value without a translation reads as the unknown word, not its code")
end)()

-- ---------- buy orders: the words and the arithmetic of the page (ECPanelWantedText) ----------
;(function()
    local T = "IGUI_MinidoracatEconomy_"
    package.loaded["MinidoracatEconomy/ECPanelWidgets"] = true
    C.UI = { T = T, amountText = tostring }
    C.PanelWidgets = { currencyLabel = function(id) return "cur:" .. tostring(id) end,
        marketError = function(args) return "market:" .. tostring(args.error) end,
        titledName = function(name, st) return st and st.title and (name .. "|" .. st.title) or name end }
    C.itemLabel = function(t) return "item:" .. tostring(t) end
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECPanelWantedText.lua")
    local X = C.WantedText
    -- the server's percentage and tax (ECMarket pct; the tax never takes the whole amount)
    check(X.pct(100, 2) == 2 and X.pct(1, 2) == 1 and X.pct(0, 2) == 0 and X.pct(100, 0) == 0,
        "a fee is the market's rounded-up percentage, at least 1 while the rate is on")
    local net, tax = X.net(60, 5)
    check(net == 57 and tax == 3, "a seller keeps the coins net of the sales tax")
    net, tax = X.net(1, 50)
    check(net == 1 and tax == 0, "the tax never takes the last coin")
    -- conditions and options
    check(X.condText(nil) == nil and X.condText({ new = true }) == T .. "Wanted_Cond_New"
        and X.condText({ minPct = 80 }) == T .. "Wanted_Cond_Min|80", "a condition reads as words, none as nothing")
    check(X.optionText({ kind = "coin", unitPrice = 2, currency = "survivor" }) == T .. "Wanted_Each|2 cur:survivor"
        and X.optionText({ kind = "item", perUnit = 1, item = "Base.Bandage" }) == T .. "Wanted_EachItems|1|item:Base.Bandage"
        and X.optionText({ kind = "item", perUnit = 1, item = "Base.Magazine", state = { title = "Fishing Weekly #3" } })
            == T .. "Wanted_EachItems|1|item:Base.Magazine|Fishing Weekly #3",
        "a payment option names its unit price or its items per unit, with the title vanilla gave the escrowed copy")
    -- an own order's state pill and what it holds
    check(X.status({ qty = 50, qtyTotal = 50 }) == T .. "Wanted_Status_open"
        and X.status({ qty = 30, qtyTotal = 50 }) == T .. "Wanted_Status_partial"
        and X.status({ qty = 30, qtyTotal = 50, blocked = "refund_failed" }) == T .. "Wanted_Status_blocked",
        "an order is open, partly filled, or held by a failed refund")
    local held = X.heldText({ options = { { kind = "coin", currency = "survivor", held = 60 },
        { kind = "item", item = "Base.Bandage", held = 30 } } })
    check(held == T .. "Card_Join2|" .. T .. "Wanted_HeldCoins|60 cur:survivor|" .. T .. "Wanted_HeldItems|30|item:Base.Bandage",
        "what an order holds names its coins and its escrowed items")
    check(X.heldText({ options = {} }) == T .. "Wanted_HeldNone", "an order holding nothing says so")
    -- refusals: the order's own codes first, then the market's, never the code
    check(X.errorText({ error = "price_range", min = 1, max = 99 }) == T .. "Wanted_Error_price_range|1|99"
        and X.errorText({ error = "price_range", max = 99 }) == T .. "Wanted_Error_price_max|99",
        "a price bound names the bounds the server sent")
    check(X.errorText({ error = "worn", pct = 62, minPct = 80 }) == T .. "Wanted_Error_worn|62|80",
        "a worn copy names its durability and the order's floor")
    check(X.errorText({ error = "mail_confirmation_required", heavy = true }) == T .. "Delivery_ConfirmMailHeavy",
        "the mailbox question is the market's own sentence")
    known[T .. "Wanted_Error_own_order"] = "own"
    check(X.errorText({ error = "own_order" }) == "own", "a buy-order code reads as its own sentence")
    check(X.errorText({ error = "equipped" }) == "market:equipped", "any other code falls back to the market's wording")
    check(X.verdictText({ verdict = "worn", pct = 62 }) == T .. "Wanted_Verdict_worn|62"
        and X.verdictText({ verdict = "equipped" }) == "market:equipped", "a copy the order does not take says why")
    check(X.charCount("abc") == 3, "a note is counted in characters")
    check(X.errorText({ error = "insufficient_funds", needed = 102, currency = "survivor" })
        == T .. "Wanted_Error_insufficient_funds|102 cur:survivor",
        "insufficient funds quotes the server's needed amount, which is the total the write costs")
    -- the gate of each write: a frozen account may still take its order down and ignore an ask
    local base = { frozen = true, atTerminal = true, known = true, max = 5, count = 1 }
    check(X.gateCode("cancel", base) == nil and X.gateCode("dismiss", base) == nil
        and X.gateCode("fill", base) == "account_frozen" and X.gateCode("create", base) == "account_frozen"
        and X.gateCode("raise", base) == "account_frozen" and X.gateCode("offer", base) == "account_frozen",
        "frozen: cancel and dismiss stay open, every write that moves money or goods is shut")
    check(X.gateCode("cancel", { atTerminal = false }) == "not_at_terminal",
        "every write, cancel included, is made at a terminal")
    local unknown = { atTerminal = true, known = false, max = 5, count = 0 }
    check(X.gateCode("create", unknown) == "policy_unknown" and X.gateCode("raise", unknown) == "policy_unknown"
        and X.gateCode("fill", unknown) == "policy_unknown" and X.gateCode("cancel", unknown) == nil,
        "nothing that quotes the rates opens before the policy was read; an unknown fee is not zero")
    check(X.gateCode("create", { atTerminal = true, known = true, max = 0 }) == "wanted_disabled"
        and X.gateCode("create", { atTerminal = true, known = true, max = 2, count = 2 }) == "too_many_orders"
        and X.gateCode("create", { atTerminal = true, known = true, max = 2, count = 1 }) == nil,
        "creating needs buy orders switched on and a free slot")
    -- the own-order count from whichever read answered last
    local mine5 = { orders = { 1, 2, 3, 4, 5 }, max = 5 }
    check(X.ownCount({ mineCount = 4, max = 5 }, 200, mine5, 100) == 4
        and X.ownCount({ mineCount = 4, max = 5 }, 100, mine5, 200) == 5
        and X.ownCount(nil, nil, mine5, 100) == 5 and X.ownCount({ mineCount = 3, max = 5 }, 1, nil, nil) == 3,
        "the own-order count is the newer read's, never a stale list preferred for good")
    -- the dialog never outgrows its band: 1000x560 at the largest font, three payment options
    local formH, readerH, total = X.dialogBands(500, 69, 690, 2 * 47 + 6, 400, 12 + 55 + 12, 45, true)
    check(total <= 500 and formH < 690 and readerH >= 45 + 12,
        "a form taller than the band scrolls: the reader and the buttons stay inside the window")
    local f2, _, t2 = X.dialogBands(500, 69, 120, 0, 60, 79, 16, true)
    check(f2 == 120 and t2 <= 500, "a form that fits keeps its full height")
    -- keep the words module for the page block below
    C.UI, C.PanelWidgets, C.itemLabel = nil, nil, nil
end)()

-- ---------- the keyword's item types, shared by every item search (ECItemPicker.queryTypes) ----------
;(function()
    for _, m in ipairs({ "MinidoracatEconomy/ECWidgets", "MinidoracatEconomy/ECItemNames" }) do package.loaded[m] = true end
    local EC = MinidoracatEconomy
    local savedFixed, savedCat = EC.isFixedType, EC.itemCategory
    EC.isFixedType = function(script) return script == "fixed" end
    EC.itemCategory = function() return "Item" end
    -- the picker names a type the way every row does (C.itemLabel), not by the framework's name
    local labels = { ["Base.Bandage"] = "ZZ-Bandage", ["Base.Bandaid"] = "ZZ-Bandaid", ["Base.Fixed"] = "ZZ-Fixed",
        ["Base.Nails"] = "Nails" }
    local srcs = { { fullType = "Base.Bandage", name = "plain", script = "s" },
        { fullType = "Base.Bandaid", name = "plain", script = "s" },
        { fullType = "Base.Fixed", name = "plain", script = "fixed" }, { fullType = "Base.Nails", name = "plain", script = "s" } }
    C.itemLabel = function(t) return labels[t] end
    C.UI = { T = "IGUI_MinidoracatEconomy_", init = function()
        return { ItemPicker = { universe = function() return { items = srcs } end } } end }
    C.ItemNames = { revision = 0, ensure = function() end, english = function() return nil end,
        label = function() return nil end, status = function() return "ready" end }
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECItemPicker.lua")
    local P = C.ItemPicker
    local list, set = P.queryTypes("  zz-  ")
    local none, empty = P.queryTypes("")
    check(#list == 2 and set["Base.Bandage"] and set["Base.Bandaid"] and not set["Base.Fixed"]
        and none == nil and next(empty) == nil and P.queryTypes(nil) == nil,
        "a keyword names the item types whose translated or English name holds it, fixed classes skipped; no keyword names none")
    local savedMax = P.TYPES_MAX
    P.TYPES_MAX = 1
    C.ItemNames.revision = 1        -- a new index revision drops the cached answers
    check(#P.queryTypes("zz-") == 1, "the list is bounded at TYPES_MAX")
    P.TYPES_MAX = savedMax
    EC.isFixedType, EC.itemCategory = savedFixed, savedCat
    C.UI, C.ItemNames, C.ItemPicker, C.itemLabel = nil, nil, nil, nil
    for _, m in ipairs({ "MinidoracatEconomy/ECWidgets", "MinidoracatEconomy/ECItemNames" }) do package.loaded[m] = nil end
end)()

-- ---------- buy orders: the page's state machine (ECPanelWanted, controls replaced) ----------
;(function()
    local T = "IGUI_MinidoracatEconomy_"
    local function noop() end
    local savedGate, savedPanel = C.ReadGate, ISPanel
    for _, m in ipairs({ "ISUI/ISPanel", "MinidoracatEconomy/ECWidgets", "MinidoracatEconomy/ECPanelWidgets",
        "MinidoracatEconomy/ECRowActions", "MinidoracatEconomy/ECReadGate", "MinidoracatEconomy/ECDetailWindow",
        "MinidoracatEconomy/ECPanelCards", "MinidoracatEconomy/ECItemPicker", "MinidoracatEconomy/ECPanelWantedText",
        "MinidoracatEconomy/ECPanelWantedDialogs" }) do package.loaded[m] = true end
    ISPanel = { derive = function() local c = {}; c.__index = c; return c end }
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECReadGate.lua")
    C.UI = { T = T, PAD = 8, ROW = 28, CHIP_H = 26, CARD_TITLE_H = 36, fontH = { small = 16, medium = 20 },
        amountText = tostring, itemTexture = noop }
    C.PanelWidgets = { ITEM_ICON = 32, currencyLabel = function(id) return "cur:" .. tostring(id) end,
        marketError = function(a) return "market:" .. tostring(a.error) end, readError = function(c) return "read:" .. c end,
        itemBaseName = noop, remainText = tostring, closeCombo = noop, titledName = function(name) return name end }
    C.Keyboard = { invalidate = noop }
    C.DetailWindow = { close = noop, isOpen = function() return false end }
    C.itemLabel = function(t) return "item:" .. tostring(t) end
    C.wantedName = function(t, n) return (tonumber(n) or 1) > 1 and ("group:" .. tostring(t) .. "|" .. n) or C.itemLabel(t) end
    C.ItemPicker = { queryTypes = function(q)
        if q == "zz-local" then return { "Base.Bandage" }, { ["Base.Bandage"] = true } end
        return nil, {}
    end }
    local atTerminal = true
    C.nearTerminal = function() return atTerminal end
    local wire = {}
    C.sendWanted = function(command, args) wire[#wire + 1] = { command = command, args = args } end
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECPanelWanted.lua")
    local M = C.PanelWanted
    local panel = { pageVisible = function() return true end, layout = noop, updateMailTab = noop,
        isModal = function() return false end }
    local p = setmetatable({ panel = panel, mode = "mine", pageNo = 1, rows = {}, mineRows = {}, histRows = {},
        histAll = {}, actionOpen = {}, gateState = {}, combos = {}, tabs = { setItemLabel = noop, setSelected = noop },
        list = { setItems = noop }, mineList = { setItems = noop }, search = { isFocused = function() return false end },
        histBar = { blur = noop } }, M.Page)
    p.browseGate = C.ReadGate.create(function(_, rid) C.sendWanted("browse", p:browseArgs(rid)) end)
    p.mineGate = C.ReadGate.create(function(_, rid) C.sendWanted("mine", { requestId = rid }) end)
    p.histGate = C.ReadGate.create(function(_, rid) C.sendWanted("history", { requestId = rid }) end)
    p.candGate = C.ReadGate.create(function(orderId, rid)
        p.candSentFor = orderId
        C.sendWanted("candidates", { orderId = orderId, requestId = rid })
    end)
    local function last(command)
        for i = #wire, 1, -1 do if wire[i].command == command then return wire[i].args end end
    end
    local opened, cancelled = nil, nil
    p.openDialog = function(_, kind) opened = kind end
    p.confirmCancel = function() cancelled = true end
    -- the own list answers first: the rates are not known, nothing quotes them
    p:request()
    p:onReply("mine", { ok = true, requestId = last("mine").requestId, orders = { { id = "o1", item = "Base.Nails",
        qty = 5, qtyTotal = 5, options = {} } }, max = 5 })
    p.infoT = nil
    p:onCreate()
    check(opened == nil and p:gateReason("create") == T .. "Wallet_Loading" and p:info().known == false,
        "page: the own list alone opens no create dialog; the unknown policy reads as loading, not a zero fee")
    nowMs = nowMs + 700
    p.browseGate:pump(true)
    p:onReply("browse", { ok = true, requestId = last("browse").requestId, rows = {}, page = 1, pages = 1,
        feePercent = 2, taxPercent = 5, priceMin = 1, priceMax = 100, max = 5, mineCount = 4 })
    p:onCreate()
    check(opened == "create" and p:info().feePercent == 2 and p:info().count == 4,
        "page: once the policy is read the dialog opens, and the newer browse count wins over the older list")
    -- frozen at a terminal: the order can still be cancelled, nothing else
    C.wallet = { frozen = true }
    p.infoT = nil
    p:onRowAction({ view = { id = "o1", item = "Base.Nails" } }, "cancel")
    opened = nil
    p:onRowAction({ view = { id = "o1", item = "Base.Nails", options = {} } }, "fill")
    check(cancelled == true and opened == nil, "page: a frozen account reaches the cancel confirmation, never a delivery")
    C.wallet = nil
    -- a refusal that carries only its code and the requestId is shown, the snapshot kept
    p.mode, p.query = "browse", "nails"
    nowMs = nowMs + 700
    p:request()
    local rid = last("browse").requestId
    p:onReply("browse", { ok = false, error = "reply_too_large", requestId = "someone-else" })
    local ignored = p.browseError == nil
    p:onReply("browse", { ok = false, error = "reply_too_large", requestId = rid })
    check(ignored and p.browseError == "reply_too_large" and p.browseSnap ~= nil,
        "page: a bare refusal of the read in flight is shown (an older one is not) and the snapshot stays")
    -- a translated keyword goes out with the item types it names
    p.query = "zz-local"
    nowMs = nowMs + 700
    p:request()
    local types = last("browse").types
    check(type(types) == "table" and types[1] == "Base.Bandage" and last("browse").query == "zz-local",
        "page: a translated keyword is sent with the item types it names, for the server to match before paging")
    -- an order of several types is named as a group and matches a keyword that names any of its types
    p:onReply("browse", { ok = true, requestId = last("browse").requestId, query = "zz-local", page = 1, pages = 1, rows = {
        { id = "w2", item = "Base.Nails", alts = { "Base.Bandage" }, qty = 1, qtyTotal = 1, options = {} },
        { id = "w3", item = "Base.Nails", qty = 1, qtyTotal = 1, options = {} } } })
    check(#p.rows == 1 and p.rows[1].id == "w2" and p.rows[1].name == "group:Base.Nails|2",
        "page: an order of several types is listed by its group name and found by any type it takes")
    -- the candidates of another order are never shown in this fill dialog
    local got = nil
    p.dialog = { kind = "fill", ctx = { view = { id = "B" } }, onCandidates = function(_, a) got = a end }
    nowMs = nowMs + 700
    p:wantCandidates("A")
    local ridA = last("candidates").requestId
    p:wantCandidates("B")
    p:onReply("candidates", { ok = true, orderId = "A", requestId = ridA, rows = {} })
    local droppedA = got == nil
    nowMs = nowMs + 700
    p.candGate:pump(true)
    p:onReply("candidates", { ok = true, orderId = "B", requestId = last("candidates").requestId, rows = {} })
    check(droppedA and got ~= nil and got.orderId == "B", "page: a late candidate answer for order A never fills order B's dialog")
    p.dialog = nil
    -- an empty record's button goes to the orders there are
    p.mode, p.emptyAction = "history", "browse"
    p:onEmpty()
    check(p.mode == "browse", "page: the empty record's button switches to browsing")
    C.ReadGate, ISPanel = savedGate, savedPanel
    C.UI, C.PanelWidgets, C.itemLabel, C.wantedName, C.WantedText, C.PanelWanted = nil, nil, nil, nil, nil, nil
    C.Keyboard, C.DetailWindow, C.ItemPicker, C.nearTerminal, C.sendWanted = nil, nil, nil, nil, nil
    for _, m in ipairs({ "ISUI/ISPanel", "MinidoracatEconomy/ECRowActions", "MinidoracatEconomy/ECDetailWindow" }) do
        package.loaded[m] = nil
    end
    package.loaded["MinidoracatEconomy/ECPanelWidgets"] = nil
end)()

-- ---------- a market record's own amount, as the admin desk lists it (ECPanelWidgets) ----------
;(function()
    local T = "IGUI_MinidoracatEconomy_"
    local savedPanel = ISPanel
    ISPanel = { derive = function() local c = {}; c.__index = c; return c end }
    for _, m in ipairs({ "ISUI/ISPanel", "ISUI/ISComboBox", "MinidoracatEconomy/ECWidgets", "MinidoracatEconomy/ECKeyboard",
        "MinidoracatEconomy/ECRowActions", "MinidoracatEconomy/ECItemNames" }) do package.loaded[m] = true end
    C.UI = setmetatable({ T = T, fontH = {}, amountText = tostring }, { __index = function() return function() end end })
    C.itemLabel = function(t) return "item:" .. tostring(t) end
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECPanelWidgets.lua")
    local W = C.PanelWidgets
    local lots = MinidoracatEconomy.BuybackSchedule
    local offer = { bid = 5, currency = "survivor", skuRemaining = 0, resetMinute = 0,
        buyback = { enabled = true, byCurrency = { survivor = { enabled = true } } },
        bs = lots.summary(12, 137, 4, false) }
    local order = MinidoracatEconomy.CURRENCY_ORDER
    MinidoracatEconomy.CURRENCY_ORDER = { "survivor" }
    local buyOnly = W.shopRow({ id = "buy-only", item = "Base.Apple", name = "Apple", enabled = false,
        dailyCap = 2, remaining = 0, buybackCap = 10, buybackRemaining = 7,
        prices = { survivor = { price = 10, bidPrice = 5, buyback = true } } }, "survivor", offer.buyback, {})
    local hiddenRow = W.shopRow({ id = "hidden", item = "Base.Apple", name = "Apple", enabled = false,
        bs = lots.RANDOM_MORE, buybackRemaining = 0,
        prices = { survivor = { price = 10, bidPrice = 5, buyback = true } } }, "survivor", offer.buyback, {})
    check(hiddenRow.remainFull == "0" and hiddenRow.remainText == "0" and not hiddenRow.buybackCanSell,
        "a hidden total is not unlimited or part of the copied details")
    -- the card's own count on a server-wide row: this player's shares, or no line at all
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECPanelCards.lua")
    local function bought(over)
        local it = { id = "axe", item = "Base.Apple", name = "Axe", dailyCap = 20, dailyCapScope = "global", remaining = 13,
            prices = { survivor = { price = 10 } } }
        for k, v in pairs(over) do it[k] = v end
        local row, limits, full = W.shopRow(it, "survivor", offer.buyback, {}), {}, nil
        W.shopLimitLines(row, limits)                      -- the buy dialog and the copied details
        for _, line in ipairs(limits) do full = full or string.match(line, "Shop_Used.-(%d+)") end
        for _, line in ipairs(C.PanelCards.shop(nil, row, nil, "k", "t").rows) do
            if line.label == T .. "Card_BoughtToday" then return line.value .. "/" .. tostring(full) end
        end
        return "no line/" .. tostring(full)
    end
    check(bought({ mine = 2 }) == T .. "Card_Lots|2/2" and bought({ mine = 0 }) == T .. "Card_Lots|0/0"
        and bought({ used = 7 }) == "no line/nil" and bought({ dailyCapScope = "player", used = 3 }) == T .. "Card_Lots|3/3",
        "the card and the full details say what this player bought of a server-wide product, and say nothing when that count is missing")
    MinidoracatEconomy.CURRENCY_ORDER = order
    check(not buyOnly.soldOut and buyOnly.buybackCanSell and buyOnly.remainText == "7",
        "a buyback-only product shows sellable room even after the purchase allowance ran out")
    local wait = W.buybackInfo(offer)
    check(not wait.canSell and wait.shortText == T .. "Shop_BuybackRowClosedNext|02:17|4",
        "sold out before the next release: the row names both the minute and the new lots")
    offer.bs = lots.summary(12, 17, 3, true)
    local nextDay = W.buybackInfo(offer)
    check(nextDay.text == T .. "Shop_BuybackFullNextDay|00:17|3", "a full day points at the next reward day")
    offer.bs = lots.RANDOM_MORE
    local hidden = W.buybackInfo(offer)
    check(not hidden.canSell and hidden.text == T .. "Shop_RandMore" and not hidden.hasTime
        and not hidden.nextClock and not hidden.nextQty, "later random releases never show a time or quantity")
    offer.bs = lots.RANDOM_LAST
    local done = W.buybackInfo(offer)
    check(not done.canSell and done.text == T .. "Shop_RandLast" and not done.hasTime,
        "an exhausted random day doesn't promise another release")
    offer.skuRemaining = 3
    local open = W.buybackInfo(offer)
    offer.bs = lots.RANDOM_MORE
    local later = W.buybackInfo(offer)
    check(open.canSell and open.text == T .. "Shop_RandFinalOpen" and not open.hasTime
        and later.canSell and later.text == T .. "Shop_RandOpen" and not later.hasTime,
        "positive room stays sellable and distinguishes the last release from earlier ones")
    offer.accountRemaining, offer.serverRemaining = 4, 3
    check(W.buybackInfo(offer).code == "account_cap", "account room below the bid takes priority over a release")
    offer.accountRemaining = 5
    check(W.buybackInfo(offer).code == "server_cap", "server room below the bid takes priority over a release")
    check(W.recordAmountText({ kind = "wanted_sold", payItem = "Base.Bandage", payQty = 3 }) == T .. "Card_ItemQty|item:Base.Bandage|3"
        and W.recordAmountText({ kind = "wanted_filled", payItem = "Base.Bandage", payQty = 2 }) == T .. "Card_ItemQty|item:Base.Bandage|2",
        "admin record: a buy order paid in items lists the items and their count, never a zero")
    check(W.recordAmountText({ kind = "wanted_raised", price = 12 }) == T .. "Wanted_Each|12"
        and W.recordAmountText({ kind = "wanted_offer_met", price = 15 }) == T .. "Wanted_Each|15",
        "admin record: a raise and an asking price met are prices per unit and say so")
    check(W.recordAmountText({ kind = "sold", price = 40 }) == "40" and W.recordAmountText({ kind = "expired" }) == nil,
        "admin record: every other record keeps its gross price; a record with none has no amount")
    -- the statement: a reserved-bucket mirror line is not a line; a ring line or an older file
    -- line (no availableBefore) always is; the viewer's own account is never the other side
    check(W.isMirrorLine({ delta = 50, availableBefore = 100, availableAfter = 100 })
        and not W.isMirrorLine({ delta = -50, availableBefore = 150, availableAfter = 100 })
        and not W.isMirrorLine({ amount = -50, before = 150, after = 100 })
        and not W.isMirrorLine({ delta = -50 }),
        "statement: only a line that left the spendable balance as it was is a mirror")
    local savedIsMe = C.isMe
    C.isMe = function(n) return n == "me" end
    check(W.otherParty("me") == nil and W.otherParty("bob") == "bob" and W.otherParty(nil) == nil,
        "statement: the viewer's own account is never named as the counterparty")
    C.isMe = savedIsMe
    ISPanel, C.UI, C.itemLabel, C.PanelWidgets = savedPanel, nil, nil, nil
    for _, m in ipairs({ "ISUI/ISPanel", "ISUI/ISComboBox", "MinidoracatEconomy/ECWidgets", "MinidoracatEconomy/ECKeyboard",
        "MinidoracatEconomy/ECRowActions", "MinidoracatEconomy/ECItemNames" }) do package.loaded[m] = nil end
end)()

-- ---------- the admin integration page, with rendering and engine controls replaced ----------
;(function()
    local classes = {}
    ISPanel = {
        derive = function(_, name)
            local class = {}
            class.__index = class
            classes[name] = class
            return class
        end,
    }
    package.loaded["ISUI/ISPanel"] = true
    package.loaded["MinidoracatEconomy/ECRowActions"] = true
    package.loaded["MinidoracatEconomy/ECDetailWindow"] = true
    local details = {}
    C.DetailWindow = {
        open = function(owner, key, title, value) details[#details + 1] = { owner = owner, key = key, title = title, value = value } end,
        update = function() return false end,
        close = function(owner) details.closedBy = owner end,
    }
    local rowTargets = {}
    C.RowActions = { targets = function() return rowTargets end }
    local dialogs = {}
    local function noop() end
    C.UI = { PAD = 8, T = "IGUI_MinidoracatEconomy_", CARD_TITLE_H = 28, STAMP_SAMPLE = "0000-00-00 00:00",
        fontH = { small = 16, medium = 20 }, amountText = tostring, currencyName = C.currencyName,
        stampText = function(ms) return "t" .. tostring(ms) end, wrapText = function(s) return { s } end,
        textWidth = function(s) return #tostring(s) end, fitText = function(s) return s end,
        text = noop, textRight = noop, card = noop, theme = {},
        framework = { Dialog = {
            show = function(opts) dialogs[#dialogs + 1] = opts; return { n = #dialogs } end,
            close = noop } } }
    MinidoracatEconomy.sortSafe = function(list, lt) table.sort(list, lt) end
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECAdminEntitlements.lua")
    local A = C.AdminEntitlements
    local Page = classes.MinidoracatEconomyAdminEntPage
    local T = "IGUI_MinidoracatEconomy_"
    local function has(s, part) return type(s) == "string" and string.find(s, part, 1, true) ~= nil end
    -- the order status words this client has (an unknown status is the unknown word, tested above)
    known[T .. "Ent_OrderStatus_paid"], known[T .. "Ent_OrderStatus_refunded"] = "paid", "refunded"

    -- what an order bought, and its status
    check(E.contentText({ kind = "permanent", quantity = 2 }) == T .. "Ent_Content_Permanent|2",
        "a bought-outright order names its slots")
    check(E.contentText({ kind = "rental", quantity = 1, rentalNo = 2 }) == T .. "Ent_Content_New|2|1",
        "a new rental names its place and slots")
    check(E.contentText({ kind = "rental", quantity = 2, rentalNo = 1, renewal = true }) == T .. "Ent_Content_Renewal|1|2",
        "a renewal is a renewal")
    check(E.contentText({ kind = "rental", quantity = 2, rentalNo = 1, renewal = true, auto = true })
        == T .. "Ent_Content_Auto|1|2", "a scheduler renewal is an auto-renewal, not a plain renewal")
    check(E.contentText({ kind = "rental", quantity = 1 }) == T .. "Ent_Content_NewGone|1",
        "a rental the account no longer holds is named as removed")
    local pending = { status = "paid", durable = { status = "pending" } }
    check(E.statusText(pending, true) == "paid", "an instant product never shows a save state")
    check(E.statusText(pending, false) == T .. "Ent_StatusUnsaved|paid", "a product that waits for the save says so")
    check(E.statusText({ status = "paid", durable = { status = "confirmed" } }, false) == "paid",
        "a saved order shows only its status")
    check(E.statusText({ status = "refunded", durable = { status = "confirmed" }, refund = { durable = { status = "pending" } } }, false)
        == T .. "Ent_StatusUnsaved|refunded"
        and E.statusText({ status = "refunded", durable = { status = "pending" }, refund = { durable = { status = "confirmed" } } }, false)
        == "refunded"
        and E.statusText({ status = "refunded", durable = { status = "confirmed" }, refund = { durable = { status = "pending" } } }, true)
        == "refunded",
        "a refund shows its own save state, not the payment's; an instant product shows none")

    -- the one real reason a rental's auto-renew is paused
    local plan = { rentalEnabled = true, autoRenewAllowed = true, rentalPrice = 250, rentalCurrency = "survivor",
        rentalDays = 7, rentalLimit = 5 }
    local agreed = { price = 250, currency = "survivor", days = 7 }
    local function tag(state, p, ent, terms)
        local s, token = E.autoTag({ autoRenewState = state, autoTerms = terms or agreed }, p, ent or { rentalCommitted = 2 })
        return s, token
    end
    check(tag("on", plan) == T .. "Ent_AutoTag_on" and select(2, tag("on", plan)) == "textMuted", "auto-renew on")
    check(tag("off", plan) == T .. "Ent_AutoTag_off", "auto-renew off")
    check(tag("paused_system", plan) == T .. "Ent_AutoTag_system" and select(2, tag("paused_system", plan)) == "warn",
        "held by the server")
    check(tag("paused_terms", plan, { rentalCommitted = 9 }, { price = 200, currency = "survivor", days = 7 })
        == T .. "Ent_AutoTag_terms", "agreed terms that differ from the plan come first, even over the limit")
    check(tag("paused_terms", plan, { rentalCommitted = 6 }) == T .. "Ent_AutoTag_limit", "over the rental limit")
    local stopped = { rentalEnabled = false, autoRenewAllowed = true, rentalPrice = 250, rentalCurrency = "survivor",
        rentalDays = 7, rentalLimit = 5 }
    check(tag("paused_terms", stopped) == T .. "Ent_AutoTag_stopped", "the plan stopped renting")
    local disallowed = { rentalEnabled = true, autoRenewAllowed = false, rentalPrice = 250, rentalCurrency = "survivor",
        rentalDays = 7, rentalLimit = 5 }
    check(tag("paused_terms", disallowed) == T .. "Ent_AutoTag_disallowed", "the plan does not allow auto-renew")
    check(tag("paused_terms", nil) == T .. "Ent_AutoTag_paused", "no plan to compare: a plain pause, no invented reason")

    -- rental lines: what is left in days from two days up, hours below that (no "1 days")
    local now = 1000000000
    local line = E.rentalLine(1, { quantity = 2, state = "active", paidUntil = now + 7 * 86400000 + 3 * 3600000 }, now, 0)
    check(line == T .. "Ent_RentalLine_active|1|2|t" .. tostring(now + 7 * 86400000 + 3 * 3600000) .. "|" .. T .. "Ent_Days|7",
        "an active rental shows its end and whole days left")
    check(has(E.rentalLine(1, { quantity = 2, state = "paused_terms", paidUntil = now + 5 * 3600000 }, now, 0),
        T .. "Ent_Hours|5"), "under a day left is shown in hours")
    check(E.remainingText(2 * 86400000) == T .. "Ent_Days|2", "two days left is the first day count")
    check(E.remainingText(2 * 86400000 - 1) == T .. "Ent_Hours|48", "just under two days is shown in hours, never as 1 day")
    check(E.rentalLine(2, { quantity = 1, state = "grace", paidUntil = now - 10, graceUntil = now + 900 }, now, 0)
        == T .. "Ent_RentalLine_grace|2|1|t" .. tostring(now + 900), "a rental in grace shows the grace end")
    check(E.rentalLine(3, { quantity = 1, state = "expired" }, now, 0) == T .. "Ent_RentalLine_expired|3|1", "expired")
    check(E.rentalLine(4, { quantity = 1, state = "pending" }, now, 0) == T .. "Ent_RentalLine_pending|4|1",
        "a new rental waiting for the save")

    -- the settings file problem a source reports, in its own words or Economy's
    known["IGUI_MVM_Paid_FileErr_invalid_plan"] = "VMDETAIL"
    known["IGUI_MVM_Paid_Name_rentalLimit"] = "RentLimit"
    check(A.problemText({ key = "IGUI_MVM_Paid_FileErr_invalid_plan", field = "IGUI_MVM_Paid_Name_rentalLimit",
        ref = "rent.limit" }) == T .. "Ent_FileProblem|VMDETAIL|RentLimit|rent.limit",
        "the source's sentence gets the field's name and the file key")
    check(A.problemText({ key = "IGUI_MVM_Paid_FileErr_invalid_plan", field = "IGUI_Missing_Field", ref = "rent.limit" })
        == T .. "Ent_FileProblem|VMDETAIL|rent.limit|rent.limit", "a field without a name falls back to the file key")
    known["IGUI_MVM_Paid_FileErr_invalid_plan"], known["IGUI_MVM_Paid_Name_rentalLimit"] = nil, nil
    local fallback = A.problemText({ key = "IGUI_MVM_Paid_FileErr_invalid_plan", ref = "rent.limit" })
    check(fallback == T .. "Ent_FileProblem|" .. T .. "Ent_FileProblemGeneric|rent.limit" and not has(fallback, "FileErr"),
        "without the source's translations: Economy's own sentence with the file key, never the code")
    check(A.problemText({ key = "IGUI_MVM_Paid_FileErr_other" }) == T .. "Ent_FileProblem|" .. T .. "Ent_FileProblemPlain",
        "no file key to show: the plain sentence")
    check(A.problemText(nil) == nil, "no problem, no sentence")

    -- the refund dialog says what goes back to whom and what happens to the slots
    local function lines(o) return table.concat(A.refundLines(o, "bob", "CONTENT", 0), "\n") end
    local permanent = lines({ kind = "permanent", quantity = 2, amount = 2000, currency = "survivor", at = 7,
        refundEffect = "units" })
    check(has(permanent, T .. "Ent_RefundLine|2000 cur:survivor|bob") and has(permanent, T .. "Ent_Pair|CONTENT|t7")
        and has(permanent, T .. "Ent_Effect_units|2") and not has(permanent, "Ent_EffectAutoOff")
        and has(permanent, T .. "Ent_NoUndo"), "a bought-outright refund takes the slots back and cannot be undone")
    local previous = lines({ kind = "rental", quantity = 1, amount = 250, currency = "survivor", at = 7, rentalNo = 2,
        refundEffect = "previous", previousUntil = 99 })
    check(has(previous, T .. "Ent_Effect_previous|2|t99") and has(previous, T .. "Ent_EffectAutoOff"),
        "a rental's latest period goes back to the previous one and its auto-renew closes")
    check(has(lines({ kind = "rental", rentalNo = 2, refundEffect = "remove" }), T .. "Ent_Effect_remove|2"), "a rental is removed")
    check(has(lines({ kind = "rental", refundEffect = "cancel" }), T .. "Ent_Effect_cancel"), "a waiting new rental is cancelled")
    local money = lines({ kind = "rental", refundEffect = "money" })
    check(has(money, T .. "Ent_Effect_money") and not has(money, "Ent_EffectAutoOff"),
        "a removed rental's refund is money only, with no auto-renew to close")

    -- source names: the registered key, else the display name, else the mod id
    known["IGUI_MVM_SourceName"] = "Vehicle Manager"
    check(E.sourceName({ sourceNameKey = "IGUI_MVM_SourceName", sourceMod = SRC }) == "Vehicle Manager", "the source's own key")
    check(E.sourceName({ sourceNameKey = "IGUI_Not_Here", sourceName = { EN = "VM", CH = "VMCH" }, sourceMod = SRC }) == "VM",
        "a key this client lacks falls back to the display name")
    check(E.sourceName({ modId = "SomeMod" }) == "SomeMod", "nothing else: the mod id")

    local function control()
        return { setEnabled = function(self, on) self.enabled = on end, setText = function(self, v) self.value = v end,
            getText = function(self) return self.value or "" end, getIsVisible = function(self) return self.visible ~= false end,
            isFocused = function() return false end, _entry = {} }
    end
    local function list()
        local l = control()
        l.width, l.height, l.rowHeight, l.items = 600, 200, 30, {}
        l.refundLabel = "REFUND"
        l.setItems = function(self, items) self.items = items end
        l.getSelectedItem = function() return nil end
        l.setSelectedIndex = noop
        l.resize = noop
        return l
    end
    local function page()
        local io = { sent = {}, pending = false, write = true }
        local p = setmetatable({
            owner = { readAllowed = function() return true end, writeAllowed = function() return io.write end, offsetMin = 0 },
            section = "accounts", tabs = control(), planList = list(), orderList = list(), accountField = control(),
            lookupButton = control(), allButton = control(), moreButton = control(), idsToggle = control(), productChips = {},
            rentalsButton = (function() local b = control(); b.visible = false; return b end)(),
            layout = noop, invalidateKeyboard = noop, getIsVisible = function() return true end,
            isPending = function() return io.pending end,
            newRequestId = function() return "admin-" .. (#io.sent + 1) end,
            send = function(command, args)
                io.sent[#io.sent + 1] = { command = command, args = args }
                io.pending = true
                return true
            end,
        }, Page)
        return p, io
    end
    local function receive(p, io, args)
        if p:matchesReply(args) then io.pending = false end
        p:onReply(args)
    end
    local function row(id, at, user, extra)
        local r = { username = user or "bob", sourceMod = SRC, productId = PROD, orderId = id, at = at, kind = "permanent",
            quantity = 1, amount = 500, currency = "survivor", status = "paid", instant = true, refundable = true,
            refundEffect = "units" }
        for k, v in pairs(extra or {}) do r[k] = v end
        return r
    end

    -- every account's orders, a page at a time; the cursor is the last row's time and id
    local p, io = page()
    p.ordersWanted = true
    p:tick(0)
    check(io.sent[1] and io.sent[1].args.action == "orders" and io.sent[1].args.before == nil,
        "no filter: the page reads every account's orders from the top")
    receive(p, io, { ok = true, requestId = io.sent[1].args.requestId, more = true,
        orders = { row("1:3", 300), row("1:2", 200, "amy") } })
    check(#p.orders.rows == 2 and p.orders.more == true and #p.orderList.items == 2, "the first page is shown")
    check(p.orderRows[1].cells[2] == "bob" and #p.orderRows[1].cells == 5, "every account's list has a player column")
    p:onMore()
    local before = io.sent[2] and io.sent[2].args.before
    check(before and before.at == 200 and before.id == "1:2", "show earlier asks after the last row shown")
    receive(p, io, { ok = true, requestId = io.sent[2].args.requestId, more = false,
        orders = { row("1:2", 200, "amy"), row("1:1", 100) } })
    check(#p.orders.rows == 3 and p.orders.rows[3].orderId == "1:1" and p.orders.more == false,
        "the next page is appended once, a repeated row is not doubled")
    p:onMore()
    check(#io.sent == 2, "nothing earlier left: show earlier sends nothing")
    receive(p, io, { ok = true, requestId = "someone-else", orders = {} })
    check(#p.orders.rows == 3, "a reply to another request changes nothing")

    -- a row filters the page to that player and product
    p:onOrderRow(p.orderList.items[2])
    local acc = io.sent[3] and io.sent[3].args
    check(p.accountUser == "amy" and acc and acc.action == "account" and acc.username == "amy"
        and p.accountField.value == "amy", "a row's player becomes the filter")
    receive(p, io, { ok = true, requestId = acc.requestId, entries = {
        { sourceMod = SRC, productId = "other_slot", orders = {} },
        { sourceMod = SRC, productId = PROD, instant = false, plan = plan, entitlement = { usable = 1, rentals = {} },
            orders = { row("1:4", 50, nil, { username = nil, durable = { status = "pending" } }),
                row("1:5", 60, nil, { username = nil, durable = { status = "confirmed" }, refundable = false }) } } } })
    check(p.entrySel == 2, "the filtered account opens on the product of the row that was picked")
    check(#p.orderRows == 2 and p.orderRows[1].order.orderId == "1:5" and #p.orderRows[1].cells == 4,
        "the account's orders: newest first, no player column")
    check(p.orderRows[2].cells[4] == T .. "Ent_StatusUnsaved|paid" and p.orderRows[1].refundable == false,
        "a product that waits for the save shows it; a row the server will not refund has no refund")
    p:onAll()
    check(p.accountUser == nil and io.sent[4] and io.sent[4].args.action == "orders" and io.sent[4].args.before == nil,
        "all: back to every account, read again from the top")
    receive(p, io, { ok = true, requestId = io.sent[4].args.requestId, orders = { row("1:3", 300),
        row("1:9", 90, "amy", { productId = "other_slot", instant = false, durable = { status = "pending" } }) } })
    check(p.orderRows[1].cells[5] == "paid" and p.orderRows[2].cells[5] == T .. "Ent_StatusUnsaved|paid",
        "an instant product's row never shows a save state; a waiting product's does")
    check(has(p.orderRows[1].cells[3], T .. "Ent_Pair|") and has(p.orderRows[1].cells[3], "Ent_Content_Permanent|1"),
        "two products in one list: the content names its product")

    -- the keyboard walks every control the accounts section shows, the row's own button included
    rowTargets = { "refund-button" }
    p.allButton.visible = false
    local ring = p:keyboardTargets()
    check(#ring == 7 and ring[1].control == p.tabs and ring[2].control == p.accountField._entry
        and ring[3].control == p.lookupButton and ring[4].control == p.orderList and ring[5].controls == rowTargets
        and ring[6].control == p.moreButton and ring[7].control == p.idsToggle,
        "accounts: tabs, account box, look up, the list, the row's refund, show earlier, show IDs")
    p.rentalsButton.visible = true
    ring = p:keyboardTargets()
    check(#ring == 8 and ring[4].control == p.rentalsButton, "the all-rentals button is on the keyboard ring when it is shown")
    p.rentalsButton.visible = false

    -- rentals the page has no room for open in the shared detail window, every one in full
    local many = {}
    for i = 1, 10 do
        many[i] = { id = "r" .. i, quantity = 1, state = "expired", autoRenewState = i == 10 and "paused_system" or "off" }
    end
    local zoeEntry = { sourceMod = SRC, productId = PROD, plan = plan, entitlement = { rentals = many, rentalCommitted = 1 } }
    local listing = A.rentalsText(zoeEntry, now, 0)
    local lineCount = select(2, string.gsub(listing, "\n", "")) + 1
    check(lineCount == 10 and has(listing, T .. "Ent_RentalLine_expired|10|1") and has(listing, T .. "Ent_AutoTag_system")
        and has(listing, T .. "Ent_AutoTag_off"), "the full rental list has every rental, each with its auto-renew label")
    local p2 = page()
    p2.accountUser, p2.account, p2.entrySel = "zoe", { username = "zoe", entries = { zoeEntry } }, 1
    p2.entryKey = SRC .. "\1" .. PROD
    p2:onAllRentals()
    local opened = details[#details]
    check(opened ~= nil and opened.owner == p2 and opened.value == A.rentalsText(zoeEntry, MinidoracatEconomy.now(), 0)
        and has(opened.title, "zoe"), "the all-rentals button opens the shared detail window on that account's rentals")
    p2:onAll()
    check(details.closedBy == p2, "leaving the account closes its rental list")
    p.section = "plans"
    ring = p:keyboardTargets()
    check(#ring == 2 and ring[2].control == p.planList, "plans: the tabs and the product list only")
    p.section = "accounts"

    -- a refund: the dialog, a required reason, one send
    io.pending = false
    local target = p.orderRows[1]
    p:openRefund(target)
    local d = dialogs[#dialogs]
    check(#dialogs == 1 and d.danger == true and d.input ~= nil and d.confirmText == T .. "Ent_RefundConfirm|500 cur:survivor"
        and has(d.text, T .. "Ent_RefundLine|500 cur:survivor|bob") and has(d.text, T .. "Ent_Reason"),
        "the refund dialog names the amount and the account and asks for a reason")
    local count = #io.sent
    d.onResult(true, "   ")
    check(#io.sent == count and #dialogs == 2 and string.sub(dialogs[2].text, 1, #(T .. "Ent_ReasonMissing"))
        == T .. "Ent_ReasonMissing", "a blank reason sends nothing and asks again, saying why first")
    dialogs[2].onResult(true, "Player misclick")
    local sentRefund = io.sent[count + 1] and io.sent[count + 1].args
    check(#io.sent == count + 1 and sentRefund.action == "refund" and sentRefund.username == "bob"
        and sentRefund.orderId == "1:3" and sentRefund.productId == PROD and sentRefund.reason == "Player misclick",
        "the confirmed refund is sent once, for that order, with its reason")
    d.onResult(true, "again")
    check(#io.sent == count + 1, "a refund in flight is never sent a second time")
    io.pending = false
    p:onTimeout()
    check(#io.sent == count + 1 and p.message.text == T .. "Ent_RefundTimeout", "a refund timeout re-sends nothing")
    p:openRefund({ refundable = false, order = row("1:8", 1) })
    check(#dialogs == 2, "a row the server will not refund opens nothing")
    io.write = false
    p:openRefund(target)
    check(#dialogs == 2 and p.message.text == T .. "Ent_ReadOnly", "a read-only admin gets no refund dialog")
    io.write = true
    p:openRefund(target)
    dialogs[#dialogs].onResult(true, "Second try")
    local last = io.sent[#io.sent].args
    receive(p, io, { ok = true, requestId = last.requestId })
    check(p.ordersWanted == true and p.message.text == T .. "Ent_RefundDone|500 cur:survivor|bob",
        "an answered refund says what went back and reads the list again")

    -- the plan footer: when, where from, the admin only for an in-game change, why, and the file
    known[T .. "Ent_Origin_admin"], known[T .. "Ent_Origin_file"] = "INGAME", "FILE"
    local foot = p:planFooter({ lastChange = { at = 5, origin = "file", actor = "file", reason = "r1" },
        source = { file = "Lua/x/paid-slots.json" } })
    check(#foot == 2 and foot[1] == T .. "Ent_Pair|" .. T .. "Ent_Pair|" .. T .. "Ent_FootChanged|t5|FILE|" .. T .. "Ent_FootReason|r1"
        and foot[2] == T .. "Ent_FootFile|Lua/x/paid-slots.json", "a file change names no actor")
    foot = p:planFooter({ lastChange = { at = 5, origin = "admin", actor = "alice" } })
    check(#foot == 1 and has(foot[1], "INGAME|alice"), "an in-game change names the admin")
    foot = p:planFooter({ lastChange = { at = 5, origin = "mystery", actor = "x" } })
    check(has(foot[1], T .. "Ent_Origin_other") and not has(foot[1], "mystery"), "an unknown origin is not shown raw")

    -- Legacy actions are bound to the selected record, not a later search.
    package.loaded["MinidoracatEconomy/ECDetailWindow"] = true
    -- (the detail window stub from above stays in place)
    C.UI.unknownText = function(_, code) return T .. "Common_Unknown" end
    C.UI.adminErrorText = function(code) return "ERR:" .. tostring(code) end
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECAdminIdentity.lua")
    local transport, seq = {}, 0
    local owner = { readAllowed = function() return true end, writeAllowed = function() return true end,
        closeDialog = function(self) self.dialog = nil end, layoutDialog = noop, updateEnabled = noop }
    local desk = setmetatable({
        page = 1, generation = 1, status = {}, owner = owner,
        getIsVisible = function() return true end, layout = noop,
        newRequestId = function() seq = seq + 1; return "identity-" .. seq end,
        isPending = function() return transport.pending ~= nil end,
        send = function(cmd, args)
            if cmd ~= "admin.identity" or transport.pending or not args.requestId then return false end
            transport.pending = args
            return true
        end,
    }, classes.MinidoracatEconomyAdminIdentity)
    local record = { name = "Pine_04", account = "Pine", state = "shared" }
    owner.openDialog = function(self, mode, info) self.dialog = info; return info end
    local card = desk:detailCard(record)
    card.actions[2].run()
    check(owner.dialog.identityRecord == record and transport.pending == nil,
        "sharing changes require a confirmed reason before a write")
    owner:closeDialog()
    owner.writeAllowed = function() return false end
    card.actions[2].run()
    check(not owner.dialog and #desk:detailCard(record).actions == 1, "read-only views cannot act even from an earlier card")
    owner.writeAllowed = function() return true end
    check(#desk:detailCard({ name = "locked", state = "disabled" }).actions == 1
        and desk:detailCard({ name = "old", state = "reserved" }).actions[2].id == "release",
        "a disabled alias cannot be reopened; reserved logins can be released")
    desk:refresh()
    desk.generation = desk.generation + 1
    desk:onReply({ ok = true, requestId = transport.pending.requestId, status = {}, page = 1, items = { { name = "Pine_40" } } })
    transport.pending = nil
    check(desk.data == nil, "an earlier list cannot replace a newer search with a similar name")
    local function submit()
        owner.dialog = { identityRecord = record }
        desk:sendDialog("ownership verified", owner.dialog)
        local req = transport.pending
        transport.pending = nil
        return req
    end
    local req = submit()
    desk:onTimeout()
    desk:pump()
    check(req.action == "disable" and req.confirm == record.name and req.account == record.account and owner.dialog == nil and has(desk.result.text, T .. "Admin_Id_ResultUnknown|Pine_04")
        and transport.pending.action == "status" and not desk:matchesReply({ requestId = req.requestId }),
        "an unanswered decision re-reads rather than sending the write twice")
    desk:onReply({ ok = true, requestId = transport.pending.requestId, status = {}, page = 1, items = {} })
    transport.pending = nil
    req = submit()
    desk:onReply({ ok = false, requestId = req.requestId, error = "write_failed" })
    check(owner.dialog == nil and not desk:canWrite() and has(desk.result.text, T .. "Admin_Id_WriteUnconfirmed|Pine_04"),
        "unconfirmed storage closes the dialog and blocks a second write")
end)()

-- ---------- another mod's "put these up for sale" (v1.Client.openAdminShop, rev 4) ----------
;(function()
    local classes = {}
    ISPanel = { derive = function(_, name)
        local class = {}
        class.__index = class
        classes[name] = class
        return class
    end }
    for _, m in ipairs({ "ISUI/ISPanel", "ISUI/ISScrollBar", "ISUI/ISComboBox", "MinidoracatEconomy/ECWidgets",
        "MinidoracatEconomy/ECItemPicker", "MinidoracatEconomy/ECDetailWindow" }) do package.loaded[m] = true end
    local T = "IGUI_MinidoracatEconomy_"
    C.UI = { T = T, fontH = { small = 16, medium = 20 }, amountText = tostring, itemName = function(t) return "name:" .. t end,
        entryText = function(e) return e and e:getInternalText() or "" end }
    local universe = { byType = { ["Watch.A"] = { fullType = "Watch.A" }, ["Watch.B"] = { fullType = "Watch.B" },
        ["Watch.C"] = { fullType = "Watch.C" }, ["Base.Battery"] = { fullType = "Base.Battery" } } }
    C.ItemPicker = { universe = function() return universe end }
    MinidoracatEconomy.CURRENCY_ORDER = { "survivor" }
    local admin = false
    C.AdminPanel = { canWrite = function() return admin end }
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECAdminShop.lua")
    local S, Page = C.AdminShop, classes.MinidoracatEconomyAdminShopPage
    local editor = C.AdminShopSchedule
    do
        local rule = "R:2:2:5:15:1080:1320:120"
        local r = editor.randomState(rule, 360)
        local single = { random = true, rand = r, capText = "24", slots = {} }
        local ev = editor.evaluateSingle(single, 360)
        check(r.start == "00:00" and r.finish == "04:00" and ev.canApply and ev.encoded == rule,
            "random times after midnight round-trip relative to the 06:00 reset")
        local draw = editor.todayTable(rule, "1085:11,1300:13", "20261218", 2, 1085)
        r.gap = "241"
        check(not editor.evaluateSingle(single, 360).canApply and draw.day == "2026-12-18" and draw.remaining == 9
            and draw.rows[1].open and not draw.rows[2].open and draw.total == 24
            and editor.todayTable(rule, nil, "20261218", 0, 0).missing and editor.todayTable(rule, "1085:11", "", 0, 0).missing,
            "an invalid draft does not change the stored draw; missing data is not all-day availability")
        r.gap = "120"
        local group = { mode = "random", rand = r, items = { { name = "A", cap = 24 }, { name = "B", cap = 9 } } }
        local bad = editor.evaluateBatch(group, 360)
        group.items[2].cap = 10
        check(not bad.canApply and bad.itemRows[2].status == "bad" and editor.evaluateBatch(group, 360).encoded == rule,
            "one invalid daily limit blocks the whole random batch")
        r.minQ, r.maxQ = "600000", "700000"
        local impossible = editor.evaluateRandom(r, 360)
        r.minQ = "400000"
        local partial = editor.evaluateRandom(r, 360)
        check(impossible.problem and not impossible.lo and partial.lo == 800000 and partial.hi == 1000000,
            "the legal cap interval is intersected with the product ceiling")
    end
    local state = { capText = "20", usedText = "15", countText = "2", multi = true, atOffset = 719,
        slots = editor.splitSlots(20, 2, 360, true) }
    local early = editor.evaluateSingle(state, 360)
    state.atOffset = 720
    local late = editor.evaluateSingle(state, 360)
    check(early.remaining == 0 and late.remaining == 5 and late.encoded == "0:10,720:10",
        "trial of a new split deducts prior sales from the formerly uncapped SKU")
    state.slots[2].time = "01:00"
    local overnight = editor.evaluateSingle(state, 360)
    check(overnight.rowNextDay[2] and overnight.rowCum[2] == 20 and editor.clockLabel(360, 1140) == T .. "Admin_Shop_SchedNextDay|01:00",
        "at 06:00 reset the next-day label belongs to the clock, not the total")
    state.slots[1].time, state.slots[2].time = "10:00", "08:00"
    state.slots[3], state.countText = { time = "09:00", qty = "1" }, "3"
    local reversed = editor.evaluateSingle(state, 360)
    check(not reversed.canApply and reversed.rowTimeErr[2] and reversed.rowTimeErr[3],
        "all times earlier than an already listed release are marked")

    local modal = setmetatable({ state = state, resetMin = 360, canWrite = true, body = {},
        syncAllEntries = function() end, layout = function() end, notifyKeyboard = function() end,
        recalc = function(self)
            self.ev = self.state.multi and editor.evaluateSingle(self.state, self.resetMin)
                or editor.evaluateBatch(self.state, self.resetMin)
        end }, classes.MinidoracatEconomyShopSchedule)
    state.page, state.capText, state.atOffset, state.usedText = 1, "40", 540, "6"
    state.slots[3].qty = ""
    modal:recalc()
    modal:onQuick({ ecCount = 3 })
    check(modal.ev.encoded == "0:14,480:13,960:13" and modal.ev.current == 2 and modal.ev.remaining == 21
        and modal.ev.upcoming.off == 960 and state.slots[1].time == "06:00",
        "eight-hour shortcut starts at reset and shows the second release after nine hours")
    modal:onQuick({ ecCount = 3 })
    modal:onUndo()
    check(not modal.ev.canApply and state.slots[2].time == "08:00" and state.slots[3].qty == "" and not state.undo,
        "repeating a preset does not replace undo with itself, including incomplete edits")
    local batch = { mode = "custom", page = 1, countText = "4", slots = editor.splitSlots(0, 4, 360, false),
        items = { { name = "A", cap = 3 }, { name = "B", cap = 40 }, { name = "C", cap = 2 } } }
    batch.slots[2].time = "12:13"
    modal.state = batch
    modal:recalc()
    check(not modal.ev.canApply and modal.ev.fixCount == 2 and not modal.ev.canSplit,
        "suggest the smallest cap across the entire group, not the first failing product")
    modal.baseMoved = true
    modal:onFixCount()
    check(#batch.slots == 4 and not batch.undo, "a stale catalog cannot reflow the group")
    modal.baseMoved = false
    modal:onFixCount()
    check(modal.ev.canApply and modal.ev.encoded == "0,720" and batch.items[2].cap == 40,
        "group repair replaces only times, not caps")
    modal.canWrite = false
    modal:onUndo()
    modal:onQuick({ ecCount = 4 })
    check(modal.ev.encoded == "0,720", "read-only cannot undo or change the schedule")
    modal.canWrite = true
    modal:onUndo()
    check(batch.slots[2].time == "12:13" and not modal.ev.canApply and modal.ev.fixCount == 2,
        "undo restores the original non-round times and group blocker")
    batch.capChanged = true
    modal:recalc()
    check(not modal.ev.canApply and not modal.ev.fixCount, "a pending cap change is not fixed by rescheduling")
    batch.capChanged, batch.items[2].cap = false, 0
    modal:recalc()
    check(not modal.ev.canApply and not modal.ev.fixCount, "an unlimited item cannot be fixed by reducing batches")

    local types, err = S.wanted("MinidoracatWatch", { "Watch.A" })
    check(types == nil and err == "forbidden", "a player without the admin write right is refused before any window")
    admin = true
    local many = {}
    for i = 1, S.WANTED_MAX + 1 do many[i] = "Watch.X" .. i end
    check(select(2, S.wanted("Bad Mod", {})) == "invalid_args" and select(2, S.wanted("M", "Watch.A")) == "invalid_args"
        and select(2, S.wanted("M", many)) == "invalid_args" and select(2, S.wanted(nil, {})) == "invalid_args",
        "a malformed mod id, a non-table list and more than 64 entries are refused")
    types = S.wanted("MinidoracatWatch", { "Watch.A", 7, "Watch.A", "Base.Battery", "Watch.B", "No.Such", "Watch.C" })
    check(#types == 5 and types[1] == "Watch.A" and types[2] == "Base.Battery" and types[3] == "Watch.B"
        and types[4] == "No.Such" and types[5] == "Watch.C", "repeats and non-strings are dropped, the order is kept")

    -- the page: a catalog that already sells the battery
    local opened = {}
    local p = setmetatable({ owner = {}, catalog = nil, picked = {}, pickedCount = 0, form = {} }, Page)
    p.layout, p.fillEntries, p.unfocusFields = function() end, function() end, function() end
    p.addRefusal = function() return nil end
    p.startNew = function(self, rec) self.draft = { isNew = true, item = rec.fullType }; opened[#opened + 1] = rec.fullType end
    p:queueItems("MinidoracatWatch", types)
    check(#opened == 0 and p.incoming ~= nil, "before the first catalog read the list waits")
    local catalog = { ok = true, revision = "r1", items = { { id = "battery", item = "Base.Battery" } } }
    p:onReply("catalog", catalog)
    check(#opened == 1 and opened[1] == "Watch.A" and p.incoming == nil
        and p.owner.message.text == T .. "Admin_Shop_QueueSummary|MinidoracatWatch|3|1",
        "the catalog read opens the first draft; the summary counts three drafts and one already in the shop")
    check(p:queueText() == T .. "Admin_Shop_QueueNote|MinidoracatWatch|2 " .. T .. "Admin_Shop_QueueListed|name:Base.Battery",
        "the draft's note says how many follow and names the item already sold")
    p.saveRequestId = "s1"
    p:onReply("catalog", { ok = true, requestId = "s1", id = "a", revision = "r2",
        items = { { id = "battery", item = "Base.Battery" }, { id = "a", item = "Watch.A" } } }, { action = "add" })
    check(#opened == 2 and opened[2] == "Watch.B", "a saved draft opens the next")
    p:onCancelEdit()
    check(#opened == 3 and opened[3] == "Watch.C" and p:queueText() == T .. "Admin_Shop_QueueLast|MinidoracatWatch "
        .. T .. "Admin_Shop_QueueListed|name:Base.Battery", "Cancel puts a draft aside and opens the next; the last one says so")
    p:onCancelEdit()
    check(#opened == 3 and p.draft == nil and p.queue == nil, "Cancel on the last draft ends the list")
    p:queueItems("MinidoracatWatch", { "Base.Battery", "Watch.A" })
    check(#opened == 3 and p.queue == nil and p.owner.message.text == T .. "Admin_Shop_QueueSummary|MinidoracatWatch|0|2",
        "a list the shop already sells opens nothing and says so")
    p:queueItems("MinidoracatWatch", { "Watch.B", "Watch.C" })
    p:startEdit("battery")
    p.saveRequestId = "s2"
    p:onReply("catalog", { ok = true, requestId = "s2", id = "battery", revision = "r3", items = catalog.items }, { action = "set" })
    check(#opened == 4 and p.queue == nil and p.draft.id == "battery", "opening a saved row ends the list")
    p.saveError, p.scheduleReq = "rejected", { draft = p.draft }
    p:onTimeout("admin.catalog")
    check(p.saveError == "rejected" and p.scheduleReq == nil and p.draft.id == "battery",
        "a timed-out schedule read preserves the product draft and its original save error")
    local draw = MinidoracatEconomy.BuybackSchedule
    p.draft.name, p.draft.scheduleState, p.draft.scheduleBs = "unsaved", "unloaded", draw.RANDOM_MORE
    local fresh = { revision = "r3", items = { { id = "battery", item = "Base.Battery", bs = draw.RANDOM_LAST } } }
    p:onReply("catalog", fresh)
    local last = p.draft.scheduleBs
    fresh.items[1].bs = draw.RANDOM_MORE
    p:onReply("catalog", fresh)
    check(last == draw.RANDOM_LAST and p.draft.scheduleBs == draw.RANDOM_MORE and p.draft.name == "unsaved",
        "a same-revision refresh follows the last release and reset without replacing the draft")

    -- the per-player limit on the form: what a save would leave decides the warning and "unsaved"
    local typed = "0"
    local each = { key = "perPlayerCap", entry = true, control = { getInternalText = function() return typed end } }
    local scope = { key = "dailyCapScope" }
    local form = setmetatable({ eachEntry = each.control, fields = { each, scope }, fieldByKey = { perPlayerCap = each, dailyCapScope = scope },
        sendName = function() return "" end }, Page)
    local function batch(mode, text, a, b)
        typed = text
        form.catalog = { items = { a, b } }
        form.sku = function(_, id) return form.catalog.items[id] end
        local base = Page.batchBase(form, { 1, 2 })
        form.batch = { restockMode = mode, base = base, value = {}, start = base.values }
        return form:unlimitedEach() == true
    end
    local function row(over)
        local r = { id = "x", item = "Base.Battery", qty = 1, dailyCap = 20, dailyCapScope = "global", prices = {} }
        for k, v in pairs(over) do r[k] = v end
        return r
    end
    local two, three, none = row({ perPlayerCap = 2, rs = -1 }), row({ perPlayerCap = 3, rs = -1 }), row({ rs = -1 })
    local plainTwo, plainNone = row({ perPlayerCap = 2 }), row({})
    check(batch("keep", "0", two, three) and not batch("keep", "", two, three) and batch("keep", "", two, none)
        and not batch("keep", "1", two, none) and not batch("clear", "0", two, none) and not batch("keep", "0", plainTwo, plainTwo),
        "batch: restocked rows left without a per-player limit are warned about by what the save leaves them with")
    check(not batch("random", "", two, three) and batch("random", "", plainTwo, plainNone) and batch("random", "0", two, three)
        and not batch("random", "4", plainNone, plainNone), "batch: a new restock warns only when a row would have no limit")
    batch("keep", "0", plainTwo, plainTwo)
    form.batch.value.dailyCapScope = "player"
    local shows = form:serverWide()
    batch("keep", "0", plainNone, plainNone)
    form.batch.value.dailyCapScope = "player"
    check(shows and not form:serverWide(), "batch: the limit's box stays while a picked row still has one to clear")
    -- another admin took the restocks off while this form was open: the wish to clear still goes out
    batch("clear", "", plainNone, plainNone)
    form.batch.restockAny = true
    local clears = form:batchChanges().restockSchedule
    form.batch.restockAny = false
    check(clears == "" and form:batchChanges().restockSchedule == nil,
        "batch: clearing the restock is sent for what the form opened on, and not when no row ever had one")
    form.batch = nil
    local function dirty(was, now, text, rule)
        typed = text
        form.draftBase = { perPlayerCap = was.each, dailyCapScope = was.scope, name = "" }
        form.draft = { dailyCapScope = now, scheduleState = "loaded", restock = rule or "", restockBase = was.rule or "" }
        return form:isDirty()
    end
    check(not dirty({ each = "0", scope = "player" }, "player", "3", "R:1:1:1:1:0:0:1") and not dirty({ each = "0", scope = "global" }, "global", "")
        and dirty({ each = "2", scope = "global" }, "global", "") and dirty({ each = "0", scope = "global" }, "global", "0", "R:1:1:1:1:0:0:1"),
        "a limit and a restock set aside with the server-wide scope, or an emptied box that was 0, leave nothing to save")
end)()

-- ---------- the admin buy order page (ECAdminWanted) ----------
;(function()
    local classes = {}
    ISPanel = { derive = function(_, name)
        local class = {}
        class.__index = class
        classes[name] = class
        return class
    end }
    for _, m in ipairs({ "ISUI/ISPanel", "MinidoracatEconomy/ECRowActions", "MinidoracatEconomy/ECDetailWindow" }) do
        package.loaded[m] = true
    end
    local T = "IGUI_MinidoracatEconomy_"
    local function noop() end
    C.UI = { PAD = 8, T = T, CARD_TITLE_H = 28, fontH = { small = 16, medium = 20 }, text = noop,
        textWidth = function(s) return #tostring(s) end, fitText = function(s) return s end,
        amountText = tostring, currencyName = C.currencyName, itemName = function(t) return "name:" .. t end,
        unknownText = function() return T .. "Common_Unknown" end,
        adminErrorText = function(code) return "ERR:" .. tostring(code) end, setEntryEditable = noop }
    MinidoracatEconomy.CURRENCY_ORDER = { "survivor", "cat" }
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECAdminWanted.lua")
    local W, Page = C.AdminWanted, classes.MinidoracatEconomyAdminWantedPage

    local now = 1000
    check(W.statusOf({ blocked = "refund_failed", closing = "cancelled", qty = 1, qtyTotal = 2, expiresAt = 0 }, now) == "refund_failed"
        and select(2, W.statusOf({ blocked = "refund_failed" }, now)) == "errorText", "a failed refund outranks every other state")
    check(W.statusOf({ closing = "expired", qty = 2, qtyTotal = 2, expiresAt = 5000 }, now) == "closing"
        and W.statusOf({ qty = 2, qtyTotal = 2, expiresAt = 500 }, now) == "expired"
        and W.statusOf({ qty = 1, qtyTotal = 2, expiresAt = 5000 }, now) == "partial"
        and W.statusOf({ qty = 2, qtyTotal = 2, expiresAt = 5000 }, now) == "open", "closing, expired, partial, open")
    check(W.statusText({ blocked = "mystery" }, now) == T .. "Common_Unknown", "an unknown block is the unknown word, never the code")
    check(W.condText(nil) == T .. "Admin_Wd_Cond_any" and W.condText({ new = true }) == T .. "Admin_Wd_Cond_new"
        and W.condText({ minPct = 80 }) == T .. "Admin_Wd_Cond_pct|80", "the condition: any, new only, a durability floor")

    local view = { id = "w1", owner = "bob", item = "Base.Nails", qty = 30, qtyTotal = 50, options = {
        { kind = "coin", currency = "survivor", unitPrice = 20, held = 600, fee = 10 },
        { kind = "coin", currency = "cat", unitPrice = 1, held = 0 },
        { kind = "item", perUnit = 1, item = "Base.Bandage", held = 30 } } }
    local lines = W.cancelLines(view)
    check(#lines == 4 and lines[1] == T .. "Admin_Wd_CancelHead|name:Base.Nails|30|50"
        and lines[2] == T .. "Admin_Wd_CancelRefund|600 cur:survivor"
        and lines[3] == T .. "Admin_Wd_CancelReturn|30|name:Base.Bandage" and lines[4] == T .. "Admin_Wd_CancelWarn",
        "the cancel dialog lists the held money and the escrowed items going back; an empty option is not listed")
    check(W.refundText({ cat = 30, survivor = 600 }) == "600 cur:survivor" .. T .. "Admin_Set_ListSep" .. "30 cur:cat"
        and W.refundText({}) == nil and W.refundText(nil) == nil, "the refund names every currency in registry order")

    -- a refused cancel shows the error and nothing else; a list answer to an old question is dropped
    local owner = { readAllowed = function() return true end, writeAllowed = function() return false end }
    local p = setmetatable({ owner = owner, rows = { view }, page = 1, isPending = function() return false end,
        layout = noop, invalidateKeyboard = noop }, Page)
    p.sent = { action = "cancel", requestId = "c1", ownerName = "bob" }
    p:onReply({ ok = false, error = "refund_failed", requestId = "c1", rows = {} })
    check(owner.message.text == "ERR:refund_failed" and owner.message.error == true and p.rows[1] == view,
        "a refused cancel says why and keeps the list on screen")
    p.query = "nails"
    p.sent = { action = "list", key = "old", requestId = "l1" }
    p:onReply({ ok = true, requestId = "l1", rows = {}, page = 1, pages = 1, total = 0 })
    check(p.rows[1] == view, "an answer to a search the admin moved off is not shown")
    p:onReply({ ok = true, requestId = "l1", rows = {} })
    check(p.rows[1] == view, "an answered request is not answered twice")

    -- the read-only role sees the cancel button disabled; the write role may press it
    p.searchEntry, p.ownerEntry, p.list = {}, {}, {}
    p.prevButton, p.nextButton = { setEnable = noop }, { setEnable = noop }
    p:updateEnabled()
    check(p.list.optionsDisabled == true, "read-only: force cancel disabled")
    owner.writeAllowed = function() return true end
    p:updateEnabled()
    check(p.list.optionsDisabled == false, "write role: force cancel enabled")
end)()

-- ---------- another mod's "change my daily cap" (v1.Client.openAdminSources, rev 7) ----------
;(function()
    local function noop() end
    ISCollapsableWindow = { derive = function()
        local class = {}
        class.__index = class
        return class
    end }
    local mods = { "ISUI/ISCollapsableWindow", "ISUI/ISLayoutManager", "MinidoracatEconomy/ECKeyboard",
        "MinidoracatEconomy/ECAdminPanel", "MinidoracatEconomy/ECDetailWindow", "MinidoracatEconomy/ECNavigation" }
    for _, m in ipairs(mods) do package.loaded[m] = true end
    local readable = false
    C.UI = { PAD = 8, T = "IGUI_MinidoracatEconomy_", fontH = { small = 16, medium = 20 }, color = noop, fill = noop,
        text = noop, textWidth = function() return 0 end }
    C.Keyboard, C.DetailWindow, C.Navigation, C.PanelWidgets = {}, {}, {}, { drawBadge = noop }
    C.AdminPanel = { TAB_ICONS = {}, canRead = function() return readable end }
    dofile(MEDIA .. "/client/MinidoracatEconomy/ECAdminWindow.lua")
    local AW = C.AdminWindow
    local picked, opened, window = {}, 0, nil
    AW.open = function()
        opened = opened + 1
        return window
    end
    window = { adminPanel = { showSource = function(_, id) picked[#picked + 1] = id end } }

    local function refused(id) return select(2, AW.openSources(id)) end
    check(refused("Bad Mod") == "invalid_args" and refused(nil) == "invalid_args" and refused(string.rep("a", 65)) == "invalid_args",
        "sources shortcut: a malformed mod id is refused")
    check(refused("MinidoracatQuestFor42") == "forbidden" and opened == 0,
        "sources shortcut: a player who may not read the admin pages gets no window")
    readable = true
    check(AW.openSources("MinidoracatQuestFor42") == true and opened == 1 and picked[1] == "MinidoracatQuestFor42",
        "sources shortcut: the window opens on the asking mod's source")
    window = nil
    check(refused("MinidoracatQuestFor42") == "unavailable" and #picked == 1,
        "sources shortcut: no admin window (no UI framework) is unavailable")

    ISCollapsableWindow, C.UI, C.Keyboard, C.DetailWindow, C.Navigation, C.PanelWidgets, C.AdminPanel = nil, nil, nil, nil, nil, nil, nil
    for _, m in ipairs(mods) do package.loaded[m] = nil end
end)()

-- ---------- entitlement.notice: one toast in the reader's words; an unknown code shows nothing ----------
;(function()
    local toasts = {}
    C.toast = function(s) toasts[#toasts + 1] = s end
    C.UI = { stampText = function(ms) return "t" .. tostring(ms) end, localOffsetMinutes = function() return 0 end }
    known["IGUI_MinidoracatEconomy_Ent_Toast_due"] = "due"
    local args = { code = "due", sourceMod = SRC, productId = PROD, nameKey = "K", paidUntil = 1000, graceUntil = 2000 }
    reply("entitlement.notice", args)
    check(#toasts == 1 and toasts[1] == "due|" .. E.productName(args) .. "|" .. E.sourceName(args) .. "|t2000",
        "notice: a due notice names the product, the source and the grace end")
    reply("entitlement.notice", { code = "weird", sourceMod = SRC, productId = PROD })
    reply("entitlement.notice", { code = "paused", sourceMod = SRC, productId = PROD, paidUntil = 1000 })
    reply("entitlement.notice", "junk")
    check(#toasts == 1, "notice: a code without a translation or a malformed notice shows nothing")
    known["IGUI_MinidoracatEconomy_Ent_Toast_paused_off"] = "off"
    reply("entitlement.notice", { code = "paused_off", sourceMod = SRC, productId = PROD, paidUntil = 1000, graceUntil = 2000 })
    check(#toasts == 2 and toasts[2]:sub(-6) == "|t1000",
        "notice: a pause the server made itself names the period's end like a paused notice")
    C.toast, C.UI, known["IGUI_MinidoracatEconomy_Ent_Toast_due"] = nil, nil, nil
    known["IGUI_MinidoracatEconomy_Ent_Toast_paused_off"] = nil
end)()

-- Reconciliation, player suggestions and transfers can receive a refusal with only the request id.
;(function()
    local savedRequire, savedPanel = require, ISPanel
    local classes, T = {}, "IGUI_MinidoracatEconomy_"
    local function noop() end
    local function yes() return true end
    ISPanel = { derive = function(_, name)
        local cls = {}
        cls.__index = cls
        classes[name] = cls
        return cls
    end }
    local ac = { setVisible = noop, addTo = noop,
        queryFailed = function(self, timedOut) self.timedOut = timedOut end,
        setResults = function(self, text, rows) self.results = rows; return true end }
    local client = { handlers = {}, onMarket = noop, onViews = noop, PanelWidgets = {},
        UI = { T = T, PAD = 8, fontH = { small = 16, medium = 20 }, logUnknown = noop,
            fill = noop, text = noop, entryText = tostring, signedText = tostring, currencyName = tostring,
            adminErrorText = function(code) return getText(T .. "Admin_Error_" .. code) end,
            unknownText = function(_, code) return code end,
            framework = { Autocomplete = { new = function() return setmetatable({}, { __index = ac }) end } } } }
    MinidoracatEconomy.Client, require = client, noop
    for _, name in ipairs({ "ECPlayerPicker", "ECAdminRecovery", "ECAdminTransactions", "ECAdminPanel", "ECPanelDialogs" }) do
        dofile(MEDIA .. "/client/MinidoracatEconomy/" .. name .. ".lua")
    end
    MinidoracatEconomy.Client, require, ISPanel = C, savedRequire, savedPanel
    local desk = setmetatable({ readAllowed = yes, writeAllowed = yes, updateEnabled = noop, syncPermissionContext = noop },
        classes.MinidoracatEconomyAdminPanel)
    client.AdminPanel.instance, client.AdminPanel.canRead = desk, yes
    local page = setmetatable({ owner = desk, scope = "all", page = 1, getIsVisible = yes, updateEnabled = noop,
        dropStalePicks = noop, rebuild = noop, layout = noop }, classes.MinidoracatEconomyAdminRecovery)
    desk.recoveryPage = page
    local receive = client.handlers["admin.recovery"]
    local function denied(id) return { requestId = id, ok = false, error = "forbidden" } end
    local function request(action, user)
        nowMs = nowMs + 1000
        assert(desk:sendRecovery({ action = action, username = user, page = 1 }))
        return desk.pendingRecovery.requestId
    end
    local before = { records = { { key = "kept" } } }
    page.snapshot = before
    local id = request("overview")
    receive(denied("stale"))
    receive({ ok = false, error = "forbidden" })
    receive({ ok = false, requestId = id, error = "forbidden", records = {} })
    receive({ ok = true, requestId = id })
    receive({ ok = false, requestId = id, error = "read_failed" })
    receive({ ok = false, requestId = id, error = "forbidden", username = "other" })
    check(desk.pendingRecovery and not page.readError and page.snapshot == before,
        "overview: stale, unscoped or wrong-account replies keep waiting")
    receive({ ok = true, requestId = id, scope = "all", username = "other" })
    check(desk.pendingRecovery and not page.readError and page.snapshot == before,
        "overview: a reply cannot name both an account and the whole server")
    receive(denied(id))
    check(not desk.pendingRecovery and page.readError == "forbidden" and page.snapshot == before
        and desk.message.text == T .. "Admin_Error_forbidden", "overview: refusal ends waiting without replacing rows")
    check(not desk:matchesReply("recovery", denied(id)), "a completed refusal cannot claim the slot twice")
    check(not desk:matchesReply("recovery", { requestId = id, scope = "all", ok = false, error = "forbidden" }),
        "an already consumed overview cannot claim a second denial with a scope")
    local scoped = request("overview")
    page.readError = nil
    receive({ ok = false, requestId = scoped, error = "forbidden", scope = "all" })
    check(page.readError == "forbidden" and not desk.pendingRecovery, "ordinary overview refusals still match")
    local nextId = request("overview")
    receive(denied(id))
    local fresh = { requestId = nextId, scope = "all", ok = true, records = {} }
    receive(fresh)
    check(page.snapshot == fresh and not page.readError, "a late refusal cannot swallow a new overview")
    page.scope, page.username = "user", "owner"
    local uid = request("list", page.username)
    receive({ requestId = uid, ok = false, error = "forbidden", scope = "all" })
    receive({ requestId = uid, ok = true, username = "other" })
    check(desk.pendingRecovery and page.snapshot == fresh, "account: wrong target or scope keeps waiting")
    receive({ requestId = uid, ok = true, username = page.username, scope = "all" })
    check(desk.pendingRecovery and page.snapshot == fresh, "account: a mixed scope cannot claim the request")
    receive(denied(uid))
    check(not desk.pendingRecovery and page.readError == "forbidden" and page.snapshot == fresh,
        "account: the matching refusal keeps the previous results")

    check(not desk:matchesReply("recovery", { requestId = uid, username = page.username, ok = false, error = "forbidden" }),
        "a completed account read cannot claim a second denial with a target")
    local scopedId = request("list", page.username)
    page.readError = nil
    receive({ requestId = scopedId, ok = false, username = page.username, error = "forbidden" })
    check(page.readError == "forbidden" and not desk.pendingRecovery, "ordinary account refusals still match")

    local job = { kind = "batch", items = { { key = "first" }, { key = "later" } }, i = 1,
        sent = { requestId = request("resolve", page.username), index = 1 }, counts = {}, lines = {}, cardLines = {} }
    page.job = job
    receive(denied(job.sent.requestId))
    check(not page.job and job.counts.refused == 1 and job.counts.notsent == 1 and page.snapshot == fresh,
        "batch: a permission denial stops the queue without submitting the next record")

    local late = request("list", page.username)
    nowMs = nowMs + 9000
    desk:onTimeout("admin.recovery")
    local timeout = desk.message
    nowMs = nowMs + 1000
    receive({ requestId = late, ok = true, username = page.username, records = {} })
    nowMs = nowMs + 649
    local n = #sent
    check(desk.message == timeout and page.snapshot == fresh and desk:sendRecovery({ action = "overview" })
        and #sent == n and desk:cancelDeferredRecovery(desk.pendingRecovery.requestId), "timeout: a late answer restarts the cooldown but cannot repaint the page")

    for _, kind in ipairs({ "adjust", "freeze" }) do
        local field = kind == "adjust" and "pendingAdjust" or "pendingFreeze"
        local answer = client.handlers["admin." .. kind]
        local req = { requestId = kind, username = "target" }
        desk[field], desk.message = req, nil
        answer(denied("old"))
        answer({ ok = false, username = "target", error = "forbidden" })
        answer({ ok = false, requestId = kind, username = "other", error = "forbidden" })
        answer({ ok = false, requestId = kind, error = "forbidden", perms = { write = true } })
        answer({ ok = true, requestId = kind })
        check(desk[field] == req and not desk.message and not desk.serverPerms,
            kind .. ": stale, unowned and data-bearing denials do not displace the request")
        answer(denied(kind))
        check(desk[field] == nil and desk.message and desk.message.error and desk.message.text == T .. "Admin_Error_forbidden",
            kind .. ": an unscoped refusal is visible immediately")
        desk[field], desk.message = { username = "target", requestId = "retry" }, nil
        answer(denied(kind))
        check(desk[field] and not desk.message, kind .. ": an old denial cannot consume a retry on the same account")
        answer({ requestId = "retry", username = "target", ok = false, error = "invalid_args" })
        check(not desk[field] and desk.message.text == T .. "Admin_Error_invalid_args", kind .. ": the account error still lands")
    end
    -- Drive the real send, close, cooldown and timeout handlers, not only reply matching.
    desk.modalGuard, desk.removeChild, desk.layoutDialog = { setVisible = noop }, noop, noop
    desk.g, desk.lookupUser, desk.picker = {}, "target", { close = noop }
    local function openWrite(mode)
        desk.dialog = { mode = mode, currency = "survivor", frozenTarget = true,
            boxes = { reason = "event", amount = "25", reversal = "" }, unfocusAll = noop, setVisible = noop }
        return desk.dialog
    end
    local function tick(ms)
        nowMs = nowMs + ms
        desk.permCheckedAt = nowMs
        desk:prerender()
    end
    for _, kind in ipairs({ "adjust", "freeze" }) do
        local command = "admin." .. kind
        local answer = client.handlers[command]
        local field = kind == "adjust" and "pendingAdjust" or "pendingFreeze"
        local other = kind == "adjust" and "freeze" or "adjust"
        desk[field] = { requestId = "before", username = "target" }
        answer(denied("before"))
        local beforeSend = #sent
        desk:submitDialog(openWrite(kind))
        desk.writeAllowed, desk.message = function() return false end, nil
        tick(700)
        check(#sent == beforeSend and not desk[field] and not desk.dialog and desk.message and desk.message.error
            and desk.message.text == T .. "Admin_Error_forbidden", command .. ": losing write access cancels a queued write with a visible reason")
        desk.writeAllowed = yes
        desk[field] = { requestId = "again", username = "target" }
        answer(denied("again"))
        desk:submitDialog(openWrite(kind))
        check(#sent == beforeSend and desk[field] ~= nil, command .. ": second click waits for cooldown")
        desk:closeDialog()
        tick(1000)
        check(#sent == beforeSend and not desk[field], command .. ": a cancelled deferred write never leaves")
        desk:submitDialog(openWrite(kind))
        local id = desk[field].requestId
        check(#sent == beforeSend + 1 and sent[#sent].command == command and sent[#sent].args.requestId == id,
            command .. ": a fresh submit owns the id actually sent")
        desk:closeDialog()
        local nextDialog = openWrite(other)
        desk.message = nil
        answer(denied(id))
        check(desk.dialog == nextDialog and not nextDialog.message and desk.message and desk.message.error
            and desk.message.text:find(T .. "Admin_Error_forbidden", 1, true),
            command .. ": a detached refusal reaches the footer, never the next dialog")
        desk:closeDialog()
        tick(1000)
        desk:submitDialog(openWrite(kind))
        local lateId = desk[field].requestId
        desk:closeDialog()
        nextDialog = openWrite(other)
        tick(9000)
        check(desk.message.error and not nextDialog.message and desk.dialog == nextDialog,
            command .. ": a detached timeout stays out of a new dialog")
        local timeoutMessage = desk.message
        desk.lookupUser = "different"
        answer({ ok = true, requestId = lateId, username = "target", txId = "late", frozen = true })
        check(desk.message ~= timeoutMessage and not desk.message.error and desk.message.text:find("target", 1, true)
            and desk.dialog == nextDialog and not nextDialog.message and desk.lookupUser == "different" and not desk[field],
            command .. ": late confirmation names the old target without changing the new lookup")
        desk:closeDialog()
        desk.lookupUser = "target"
    end
    local canDebit = true
    desk.isSelfName, desk.selfAdjustAllowed = yes, function() return canDebit end
    local adjust = client.handlers["admin.adjust"]
    desk.pendingAdjust = { requestId = "credit", username = "target" }
    adjust(denied("credit"))
    local debit = openWrite("adjust")
    debit.boxes.amount = "-1"
    local sentBefore = #sent
    desk:submitDialog(debit)
    canDebit = false
    tick(700)
    check(not desk.pendingAdjust and #sent == sentBefore and debit.message and debit.message.error,
        "revoking a deferred self-debit reports the cancellation without sending it")
    desk:closeDialog()
    desk:submitDialog(openWrite("adjust"))
    check(desk.pendingAdjust and sent[#sent].args.delta == 25, "a self-credit needs no debit grant")
    local lost = desk.pendingAdjust.requestId
    desk:closeDialog()
    local current = openWrite("freeze")
    desk.lookupUser = "different"
    adjust({ requestId = lost, ok = false, error = "reply_too_large" })
    check(desk.message.error and desk.message.text:find(T .. "Admin_Rec_Unknown", 1, true)
        and not current.message and desk.dialog == current and desk.lookupUser == "different",
        "a detached oversized adjustment reports unknown without replacing the current account")
    desk:closeDialog()
    page.scope, page.username, page.page, page.query = "all", nil, 1, nil
    page.isPending = function() return desk.pendingRecovery ~= nil end
    nowMs = nowMs + 1000
    page:refresh()
    local sizeId = desk.pendingRecovery.requestId
    receive({ requestId = sizeId, ok = false, error = "reply_too_large", records = {} })
    check(desk.pendingRecovery and page.snapshot == fresh, "size refusal cannot smuggle a record list")
    receive({ requestId = sizeId, ok = false, error = "reply_too_large" })
    nowMs = nowMs + 10000
    page:tick(nowMs)
    check(not desk.pendingRecovery and page.snapshot == fresh and page.readError == "reply_too_large"
        and desk.message.text == T .. "Admin_Error_reply_too_large", "oversize keeps the snapshot and does not poll again")
    page:refresh()
    local roster = { requestId = desk.pendingRecovery.requestId, scope = "all", ok = true, records = {},
        accounts = { { username = "offline" }, { username = "online", online = true } }, accountsOmitted = 82 }
    receive(roster)
    local lines = page:accountLines()
    check(not page.readError and #lines == 3 and lines[3] == T .. "Admin_Rec_OfflineOmitted|82",
        "refresh replaces a failed read with an explicit offline remainder")
    page:onRecheckAll()
    local sweep = page.job
    nowMs = nowMs + 1000
    page:pumpJob()
    check(sweep.total == 84 and sweep.counts.offline == 83 and desk.pendingRecovery.username == "online",
        "all skipped accounts count once, only the online account receives a recheck")
    receive({ requestId = sweep.sent.requestId, ok = false, error = "reply_too_large" })
    check(not page.job and sweep.counts.unknown == 1 and not sweep.counts.refused and page.snapshot == roster,
        "an oversized recheck reply stops the sweep with outcome unknown")
    nowMs = nowMs + 1000
    page:tick(nowMs)
    check(not desk.pendingRecovery and page.snapshot == roster, "no automatic read over the unknown sweep result")
    page.scope, page.username, page.sentScope, page.sentPage = "user", "owner", "owner", 1
    local decision = request("resolve", page.username)
    receive({ requestId = decision, ok = false, error = "reply_too_large" })
    nowMs = nowMs + 1000
    page:tick(nowMs)
    check(desk.message.error and desk.message.text == T .. "Admin_Rec_Unknown" and not desk.pendingRecovery,
        "an oversized decision is not reported as refused or resubmitted")

    local picker = client.PlayerPicker.create(desk, nil, nil, nil, nil, "player")
    local tx = client.PlayerPicker.create(desk, nil, nil, nil, nil, "transactions")
    desk.picker = picker
    desk.txPage = setmetatable({ txAccountPicker = tx }, classes.MinidoracatEconomyAdminTxPage)
    local players = client.handlers["admin.players"]
    local message = desk.message
    picker.sentRequestId = "lookup"
    players(denied("old"))
    players({ ok = true, requestId = "lookup" })
    players({ ok = false, requestId = "lookup", error = "read_failed" })
    players({ ok = false, requestId = "lookup", error = "forbidden", players = {} })
    players({ ok = false, requestId = "lookup", error = "forbidden", context = "transactions" })
    check(picker.sentRequestId == "lookup" and picker.ac.timedOut == nil and not picker.ac.results,
        "picker: stale, mismatched and data-bearing replies cannot consume the search")
    players(denied("lookup"))
    check(not picker.sentRequestId and picker.ac.timedOut == false and desk.message == message,
        "picker: a matching denial ends the search silently")
    tx.sentRequestId = "history"
    players(denied("lookup"))
    check(tx.sentRequestId == "history" and tx.ac.timedOut == nil, "a duplicate cannot consume the next search")
    players(denied("history"))
    check(not tx.sentRequestId and tx.ac.timedOut == false, "the transaction search consumes its own refusal")
    picker.sentRequestId = "retry"
    local rows = { { username = "found" } }
    players({ requestId = "retry", context = "player", players = rows })
    check(picker.ac.results == rows and not tx.ac.results, "only the requesting picker gets results on retry")
    check(client.PanelDialogs.transferError(denied("transfer")) == T .. "Ent_Error_forbidden",
        "transfer: a permission refusal has its own message instead of the generic error")
end)()

print(string.format("test_entitlement_client: %d checks, %d failed", checks, failures))
if failures > 0 then os.exit(1) end
