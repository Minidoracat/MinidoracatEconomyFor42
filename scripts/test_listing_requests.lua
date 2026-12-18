--[[
Listing requests (ECListingRequests + ECListingActions) - every in-game path, run by
scripts/smoke_harness.lua. The harness passes its fake PZ globals, clock and `check`; the cases file,
the whitelist, the ledger, the mailbox and every reply go through the real modules. Every check
counts toward the harness EXPECTED_ASSERTIONS. The AI exchange files are scripts/test_listing_exchange.lua,
called at the end with intake on.

Each LQ check is one server rule a player or an administrator relies on; none reads a reply the
harness built itself.
]]

local ctx = ...
local check, fire, fakePlayer = ctx.check, ctx.fire, ctx.fakePlayer
local EC = MinidoracatEconomy
local S, L = EC.Server, EC.Ledger
local R, Codec, M, V = EC.ListingRequests, EC.Codec, EC.Mailbox, EC.v1
local DAY = 86400000

-- requestable test items: an ordinary MOD single item in a category the default whitelist keeps closed
local function T(i) return "LqMod.Gizmo" .. i end
for i = 1, 31 do knownItems[T(i)] = { w = 0.1, cat = "Communications", main = "Normal" } end
knownItems["LqMod.Excluded"] = { w = 0.1, cat = "Communications", main = "Normal" }
knownItems["LqMod.Blocked"] = { w = 0.1, cat = "Communications", main = "Normal" }
knownItems["LqMod.Sight"] = { w = 0.1, cat = "LqSights", main = "Normal", itemType = "WEAPON_PART" }
knownItems["LqMod.Ring"] = { w = 0.1, cat = "Key Ring", main = "Normal" }
knownItems["LqMod.Hidden"] = { w = 0.1, cat = "Communications", main = "Normal", hidden = true }
knownItems["LqMod.Lamp"] = { w = 0.1, cat = "LqVeiled", main = "Normal" }
knownItems["LqMod.OldSight"] = { w = 0.1, cat = "LqVeiled", main = "Normal", itemType = "WEAPON_PART", obsolete = true }
-- ScriptManager.getAllItems (the category scan behind category batches): every known script. Set only
-- here, after every item above exists: the codec keeps its first non-empty scan for the whole run.
ScriptManager.instance.getAllItems = function()
    local list = {}
    for name in pairs(knownItems) do list[#list + 1] = ScriptManager.instance:FindItem(name) end
    return { size = function() return #list end, get = function(_, i) return list[i + 1] end }
end

local serial = 0
local function advance(ms) ctx.setNow(ctx.now() + ms) end
local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, value in pairs(v) do out[k] = copy(value) end
    return out
end
local function cmd(p, name, args)
    serial = serial + 1
    advance(700)
    args = args or {}
    args.requestId = args.requestId or ("lq-" .. serial)
    withCurrency(name, args)
    local sent = ctx.sent()
    local first = #sent + 1
    fire("OnClientCommand", EC.COMMAND_MODULE, name, p, args)
    for i = first, #sent do
        if sent[i].player == p and sent[i].command == name then return sent[i].args end
    end
    error("missing reply: " .. name)
end
local function req(p, args) return cmd(p, "listing.requests", args) end
local function adm(p, args) return cmd(p, "admin.requests", args) end
local function give(p, fullType)
    local it = instanceItem(fullType)
    assert(p.inventory:AddItem(it) == it)
    return it
end
local function apply(p, fullType)
    local it = give(p, fullType)
    return req(p, { action = "create", itemId = it.id, fullType = fullType }), it
end
local function allCases()
    local out = {}
    for _, c in ipairs(R.cases()) do out[#out + 1] = c end
    return out
end
local function caseOf(id)
    for _, c in ipairs(R.cases()) do if c.id == id then return c end end
    return nil
end
local function supporters(id) return EC.countKeys(caseOf(id).supporters) end
local function candidates(p)
    local reply = cmd(p, "market.candidates")
    local rows = {}
    for _, r in ipairs(reply.items or {}) do rows[r.item] = r end
    return reply, rows
end
local function sentCount(command, args)
    local n = 0
    for _, s in ipairs(ctx.sent()) do
        if s.command == command and (args == nil or args(s.args)) then n = n + 1 end
    end
    return n
end
-- no account name anywhere in a reply (keys or values, at any depth)
local function namesNone(v, names)
    if type(v) == "string" then return names[v] == nil end
    if type(v) ~= "table" then return true end
    for k, value in pairs(v) do
        if not namesNone(k, names) or not namesNone(value, names) then return false end
    end
    return true
end
local function ids(rows)
    local out = {}
    for i, r in ipairs(rows or {}) do out[i] = r.id end
    return out
end

-- ===== world =====
ctx.store()[EC.MODDATA_KEY] = nil
ctx.clearFiles()
ctx.clearSent()
worldSprites = { ["100,200,0"] = "MinidoracatEconomy_terminal_0" }
advance(61000)
fire("OnServerStarted")
local CASES_FILE = R.FILE
local boss = fakePlayer("lq-admin"); boss.role = "admin"
local reader = fakePlayer("lq-reader"); reader.role = "moderator"
local P = {}
for _, n in ipairs({ "ann", "bob", "cal", "dee", "eve", "fay", "gus" }) do
    local p = fakePlayer("lq-" .. n)
    p.x, p.y, p.inventory = 101, 200, fakeInventory(500)
    P[n] = p
end
local ann, bob, cal, dee, eve, fay, gus = P.ann, P.bob, P.cal, P.dee, P.eve, P.fay, P.gus
ctx.setOnline({ boss, reader, ann, bob, cal, dee, eve, fay, gus })
local NAMES = { ["lq-admin"] = true, ["lq-reader"] = true }
assert(cmd(boss, "terminal.register", { x = 100, y = 200, z = 0, kind = "atm" }).ok)
for n, p in pairs(P) do
    NAMES["lq-" .. n] = true
    assert(L.credit(p:getUsername(), "survivor", 500, "SYSTEM_MINT", { requestId = "lq-seed-" .. n, reasonCode = "test" }).ok)
end
-- an older category the host left open in whitelist.json that no script carries any more
local openCats = {}
for i, c in ipairs(Codec.DEFAULT.categories) do openCats[i] = c end
openCats[#openCats + 1] = "LqGone"
ctx.files()[Codec.FILE] = { lines = { EC.jsonEncode({ categories = openCats }) }, opens = 0 }
assert(Codec.load())

-- LQ-1: off by default; nothing is filed and the picker offers nothing
local info0 = R.info()
local off = apply(ann, T(1))
local candOff, rowsOff = candidates(ann)
check(info0.enabled == false and info0.external == false and info0.error == nil and off.ok == false and off.error == "disabled"
    and #allCases() == 0 and candOff.requests ~= nil and candOff.requests.enabled == false and rowsOff[T(1)].requestable ~= true,
    "LQ-1: intake is off by default; a create is refused as disabled and the picker offers no request")

-- LQ-2: who may read and who may write the review desk
local denied = adm(ann, { action = "list" })
local roCfg = adm(reader, { action = "configure", field = "external", value = true, configRev = info0.configRev })
local roList = adm(reader, { action = "list" })
check(denied.ok == false and denied.error == "forbidden" and denied.items == nil and denied.pending == nil and denied.counts == nil
    and roCfg.ok == false and roCfg.error == "forbidden" and roCfg.items == nil and R.info().enabled == false and R.info().external == false
    and roList.ok == true and roList.perms and roList.perms.read == true and roList.perms.write == false and roList.external ~= true
    and type(roList.categories) == "table",
    "LQ-2: a player is refused with no data, a read-only admin reads the desk but cannot switch it on")

-- LQ-3: each confirmation applies to a single switch and the version shown to the administrator.
local badCfg = adm(boss, { action = "configure", field = "enabled", value = "true", configRev = info0.configRev })
local on = adm(boss, { action = "configure", field = "enabled", value = true, configRev = info0.configRev })
check(badCfg.ok == false and badCfg.error == "invalid_args" and on.ok == true and on.perms.write == true
    and R.info().enabled == true and R.info().external == false,
    "LQ-3: configure refuses a non-boolean and turns intake on with the external channel still off")

do
    local second = fakePlayer("lq-second"); second.role = "admin"
    local a = adm(boss, { action = "configure", field = "external", value = true, configRev = on.configRev })
    local savedGrant = S.modData().listingGrant
    local b = adm(second, { action = "configure", field = "external", value = false, configRev = a.configRev })
    local stale = adm(boss, { action = "configure", field = "enabled", value = false, configRev = a.configRev })
    local mixed = adm(boss, { action = "configure", field = "enabled", value = false, external = true, configRev = b.configRev })
    check(a.external and b.ok and not b.external and b.enabled and stale.error == "case_stale" and mixed.error == "invalid_args"
        and R.info().enabled and not R.info().external and S.modData().listingGrant == nil,
        "LQ-30: a stale intake confirmation cannot undo another administrator's revocation")
    S.modData().listingGrant = savedGrant
    R.init()
    check(savedGrant and not R.info().external, "LQ-31: rolling the world back to its old grant cannot revive a revoked channel")
    S.modData().listingGrant = nil
end

-- LQ-4: a request takes nothing from the player
local before = { bal = copy(L.getBalance("lq-ann", "survivor")), n = #ann.inventory.items, mail = M.unclaimed("lq-ann"),
    used = M.used("lq-ann"), listings = EC.countKeys(S.modData().market.listings) }
local made, item1 = apply(ann, T(1))
local c1 = R.latest(T(1))
local balAfter = L.getBalance("lq-ann", "survivor")
check(made.ok == true and c1 ~= nil and made.id == c1.id and c1.status == "pending" and c1.owner == "lq-ann"
    and c1.supporters["lq-ann"] == true and EC.countKeys(c1.supporters) == 1 and c1.category == "Communications" and c1.rev >= 1
    and ann.inventory:contains(item1) and #ann.inventory.items == before.n + 1
    and balAfter.available == before.bal.available and balAfter.reserved == before.bal.reserved
    and M.unclaimed("lq-ann") == before.mail and M.used("lq-ann") == before.used
    and EC.countKeys(S.modData().market.listings) == before.listings,
    "LQ-4: a request files a pending case owned by the account with the owner as first supporter; no item, coin or mailbox slot moves")

-- LQ-5: the player's reply is public rows only
local row1 = made.items and made.items[1]
check(row1 ~= nil and row1.id == c1.id and row1.fullType == T(1) and row1.supporters == 1 and row1.mine == "owner"
    and row1.status == "pending" and row1.source == nil and made.external == nil and made.perms == nil and made.categories == nil
    and made.mineCount == 1 and made.counts and made.counts.pending == 1 and made.pending == 1
    and type(made.ruleRev) == "string" and made.ruleRev == Codec.ruleRev() and namesNone(made, NAMES),
    "LQ-5: a player's reply carries counts and public rows only: no account, no source, no admin fields")

-- LQ-6: one pending case per item type; a second asker is shown it, not added to it
local dup = apply(bob, T(1))
check(dup.ok == false and dup.error == "already_pending" and dup.id == c1.id and #allCases() == 1
    and caseOf(c1.id).supporters["lq-bob"] == nil and dup.items and dup.items[1] and dup.items[1].id == c1.id and dup.items[1].mine == nil,
    "LQ-6: a second request for a pending type is already_pending, names that case and does not support it for the player")

-- LQ-7: what the server checks before it files anything
local typed = req(bob, { action = "create", fullType = T(2) })
local ghost = req(bob, { action = "create", itemId = 99999999, fullType = T(2) })
local wrongType = req(bob, { action = "create", itemId = give(bob, T(2)).id, fullType = T(3) })
bob.x = 150
local away = apply(bob, T(2))
bob.x = 101
assert(cmd(boss, "admin.freeze", { username = "lq-cal", frozen = true, reason = "lq test" }).ok)
local frozen = apply(cal, T(2))
assert(cmd(boss, "admin.freeze", { username = "lq-cal", frozen = false, reason = "lq test done" }).ok)
check(typed.ok == false and typed.error == "invalid_args" and ghost.error == "item_not_found" and wrongType.error == "item_not_found"
    and away.error == "not_at_terminal" and frozen.error == "account_frozen" and #allCases() == 1 and R.latest(T(2)) == nil,
    "LQ-7: a type name alone, an item not in the backpack, a mismatched type, away from a terminal and a frozen account file nothing")

-- LQ-8: only an item refused by a closed category can be requested
assert(cmd(boss, "admin.whitelist", { action = "set", fullType = "LqMod.Excluded", mode = "exclude" }).ok)
assert(V.blockItemType("LqMod.Blocked", "LqMod"))
local openCat = apply(bob, "Base.Hammer")
local excluded = apply(bob, "LqMod.Excluded")
local modBlocked = apply(bob, "LqMod.Blocked")
local fixed = apply(bob, "Base.Sheep")
local part = apply(bob, "LqMod.Sight")
local hidden = apply(bob, "LqMod.Hidden")
check(openCat.ok == false and openCat.error == "allowed" and excluded.ok == false and excluded.error == "blocked"
    and modBlocked.ok == false and modBlocked.error == "blocked" and fixed.error == "blocked" and part.error == "blocked"
    and hidden.error == "blocked" and #allCases() == 1 and R.latest("LqMod.Excluded") == nil and R.latest("LqMod.Sight") == nil,
    "LQ-8: an open category, a host-excluded type, a MOD-blocked type, a fixed class, a weapon part and a hidden script cannot be requested")

-- LQ-9: support, the idempotent resend, the owner and a stranger
local s1 = req(bob, { action = "support", id = c1.id })
local s2 = req(bob, { action = "support", id = c1.id })
local own = req(ann, { action = "support", id = c1.id })
local stray = req(cal, { action = "undo", id = c1.id })
check(s1.ok == true and s2.ok == true and supporters(c1.id) == 2 and caseOf(c1.id).supporters["lq-bob"] == true
    and s1.supportCount == 1 and s2.supportCount == 1 and s1.items[1].mine == "support" and s1.items[1].supporters == 2
    and own.ok == false and own.error == "not_eligible" and stray.ok == false and stray.error == "not_eligible",
    "LQ-9: a supporter counts once however often it is sent; the owner cannot add a second vote and a stranger has nothing to undo")

do
    local alt = fakePlayer("lq-alias")
    alt.x, alt.y = 101, 200
    local md = S.modData()
    md.identity.merged["lq-alias"] = { into = "lq-bob", mergeId = S.newId(), epoch = md.meta.epoch, seq = md.meta.seq, at = ctx.now() }
    EC.Identity.load()
    local before = R.revision()
    local vote = req(alt, { action = "support", id = c1.id })
    check(S.principal(alt) == S.principal(bob) and vote.ok and vote.supportCount == 1 and supporters(c1.id) == 2 and R.revision() == before,
        "LQ-32: a second login of the same principal adds no vote")
    ctx.clearSent()
    R.flushSeen()
    R.flushSeen()
    check(sentCount("listing.changed") == 9 and sentCount("listing.changed", function(x) return EC.countKeys(x) ~= 0 end) == 0,
        "LQ-33: support changes coalesce into one private-data-free notice to each online player")
end

-- LQ-10: undo needs the terminal; a pending case has no result to mark seen; undo takes one supporter off
bob.x = 150
local undoAway = req(bob, { action = "undo", id = c1.id })
local seenAway = req(bob, { action = "seen", id = c1.id })
bob.x = 101
local undone = req(bob, { action = "undo", id = c1.id })
check(undoAway.ok == false and undoAway.error == "not_at_terminal" and seenAway.ok == false and seenAway.error == "not_eligible"
    and undone.ok == true and supporters(c1.id) == 1 and caseOf(c1.id).status == "pending" and undone.supportCount == 0,
    "LQ-10: undo away from a terminal is refused, a pending case cannot be marked seen; undo removes one supporter and keeps the case pending")
assert(req(bob, { action = "support", id = c1.id }).ok)
assert(req(cal, { action = "support", id = c1.id }).ok)
assert(req(cal, { action = "undo", id = c1.id }).ok)

-- LQ-11: five open requests per account; the sixth waits for a case to close
for i = 2, 5 do assert(apply(ann, T(i)).ok) end
local sixth = apply(ann, T(6))
check(sixth.ok == false and sixth.error == "owner_limit" and R.latest(T(6)) == nil and #allCases() == 5 and sixth.mineCount == 5,
    "LQ-11: an account with five pending requests is refused the sixth")

-- LQ-12: twenty supports per account
for i = 6, 10 do assert(apply(bob, T(i)).ok) end
for i = 11, 15 do assert(apply(cal, T(i)).ok) end
for i = 16, 20 do assert(apply(eve, T(i)).ok) end
assert(apply(fay, T(21)).ok)
for i = 1, 20 do assert(req(dee, { action = "support", id = R.latest(T(i)).id }).ok, "dee supports " .. T(i)) end
local over = req(dee, { action = "support", id = R.latest(T(21)).id })
local freed = req(dee, { action = "undo", id = R.latest(T(20)).id })
local swapped = req(dee, { action = "support", id = R.latest(T(21)).id })
check(over.ok == false and over.error == "support_limit" and caseOf(R.latest(T(21)).id).supporters["lq-dee"] == true
    and freed.ok == true and swapped.ok == true and swapped.supportCount == 20 and supporters(R.latest(T(20)).id) == 1,
    "LQ-12: the twenty-first support is refused until one is taken back")

-- LQ-13: the desk lists, sorts, filters and pages
local old = adm(reader, { action = "list", tab = "pending" })
local old2 = adm(reader, { action = "list", tab = "pending", page = 2 })
local many = adm(reader, { action = "list", tab = "pending", sort = "many" })
local new = adm(reader, { action = "list", tab = "pending", sort = "new" })
check(old.ok == true and old.total == 21 and old.pages == 2 and #old.items == 20 and old.items[1].id == c1.id
    and #old2.items == 1 and old2.items[1].fullType == T(21) and many.items[1].id == c1.id and many.items[1].supporters == 3
    and new.items[1].fullType == T(21) and old.counts.pending == 21 and old.pending == 21 and R.info().pending == 21
    and namesNone(old.items, NAMES),
    "LQ-13: pending cases page twenty at a time, oldest first by default, by supporters or newest on request, with no account in a row")
local q = adm(reader, { action = "list", tab = "pending", query = "Gizmo2" })
local exact = adm(reader, { action = "list", tab = "pending", fullType = T(2) })
local cat = adm(reader, { action = "list", tab = "pending", category = "Communications" })
local tool = adm(reader, { action = "list", tab = "pending", category = "Tool" })
local mine = req(dee, { action = "list", tab = "mine" })
check(q.total == 3 and exact.total == 1 and exact.items[1].fullType == T(2) and cat.total == 21 and tool.total == 0
    and mine.total == 20 and mine.supportCount == 20 and mine.mineCount == 0,
    "LQ-14: the item-type substring, the exact type and the category filter, and a player's own participations")

-- LQ-15: a batch the server cannot apply whole changes nothing
local rev0 = Codec.ruleRev()
local function ref(i)
    local c = R.latest(T(i))
    return { id = c.id, rev = c.rev, fullType = c.fullType }
end
local a, b = ref(1), ref(2)
local bStale = { id = b.id, rev = b.rev + 1, fullType = b.fullType }
local bWrong = { id = b.id, rev = b.rev, fullType = T(3) }
local twentyOne = {}
for i = 1, 21 do twentyOne[i] = ref(i) end
local refusals = {
    ro = adm(reader, { action = "allow", cases = { a, b }, ruleRev = rev0 }),
    stale = adm(boss, { action = "allow", cases = { a, bStale }, ruleRev = rev0 }),
    wrong = adm(boss, { action = "allow", cases = { a, bWrong }, ruleRev = rev0 }),
    rules = adm(boss, { action = "allow", cases = { a, b }, ruleRev = rev0 .. "x" }),
    twice = adm(boss, { action = "allow", cases = { a, a }, ruleRev = rev0 }),
    many = adm(boss, { action = "allow", cases = twentyOne, ruleRev = rev0 }),
    noWhy = adm(boss, { action = "deny", cases = { a }, ruleRev = rev0 }),
    badWhy = adm(boss, { action = "deny", cases = { a }, ruleRev = rev0, reason = "because" }),
    allowWhy = adm(boss, { action = "allow", cases = { a }, ruleRev = rev0, reason = "policy" }),
}
local probe = instanceItem(T(1))
check(refusals.ro.error == "forbidden" and refusals.stale.error == "case_stale" and refusals.wrong.error == "case_stale"
    and refusals.rules.error == "whitelist_stale" and refusals.twice.error == "invalid_args" and refusals.many.error == "invalid_args"
    and refusals.noWhy.error == "invalid_args" and refusals.badWhy.error == "invalid_args" and refusals.allowWhy.error == "invalid_args"
    and caseOf(a.id).status == "pending" and caseOf(b.id).status == "pending" and Codec.ruleRev() == rev0 and Codec.check(probe) ~= true,
    "LQ-15: a read-only admin, a stale case, a wrong type, a stale whitelist, a repeated case, more than twenty or a bad reason apply nothing")

-- LQ-16: a change in supporters is no conflict; allow opens exactly those types, atomically
local savedWorld = copy(ctx.store()[EC.MODDATA_KEY])
assert(req(eve, { action = "support", id = a.id }).ok)
local catsBefore = Codec.status().counts.categories
local annBal = copy(L.getBalance("lq-ann", "survivor"))
local listingsBefore = EC.countKeys(S.modData().market.listings)
ctx.clearSent()
local allowed = adm(boss, { action = "allow", cases = { a, b }, ruleRev = rev0 })
local ca, cb = caseOf(a.id), caseOf(b.id)
check(allowed.ok == true and ca.status == "allowed" and cb.status == "allowed" and ca.closedAt == ctx.now() and ca.reason == nil
    and Codec.check(instanceItem(T(1))) == true and Codec.check(instanceItem(T(2))) == true and Codec.check(instanceItem(T(3))) ~= true
    and Codec.ruleRev() ~= rev0 and allowed.ruleRev == Codec.ruleRev(),
    "LQ-16: allow opens the two item types only, after a supporter joined since the admin read the batch")
local apub
for _, r in ipairs(adm(reader, { action = "list", tab = "allowed" }).items) do if r.id == a.id then apub = r end end
check(apub ~= nil and apub.supporters == 4 and apub.status == "allowed" and apub.source == "game"
    and sentCount("market.whitelist") == 9 and sentCount("listing.changed", function(x) return EC.countKeys(x) == 0 end) >= 1
    and sentCount("listing.changed", function(x) return EC.countKeys(x) ~= 0 end) == 0
    and EC.countKeys(S.modData().market.listings) == listingsBefore and L.getBalance("lq-ann", "survivor").available == annBal.available
    and Codec.status().counts.categories == catsBefore,
    "LQ-16b: the closed case keeps its supporter count, every player hears the whitelist and an empty change notice, nothing is listed and no category moves")

-- LQ-17: a closed case frees the owner's slot, takes no new support and lets the item list
local late = req(gus, { action = "support", id = a.id })
local freedOwner = apply(ann, T(22))
local listed = cmd(ann, "market.list", { itemId = item1.id, price = 10 })
check(late.ok == false and supporters(a.id) == 4 and freedOwner.ok == true and listed.ok == true,
    "LQ-17: a closed case takes no support, its owner can file again and the approved item now lists")

-- LQ-18: only participants who stayed hear the result, until they have seen it
local function unread(p) return req(p, { action = "list" }).unread end
local u = { ann = unread(ann), bob = unread(bob), cal = unread(cal), gus = unread(gus) }
local bobRow
for _, r in ipairs(req(bob, { action = "list", tab = "mine" }).items) do if r.id == a.id then bobRow = r end end
bob.x = 150
local seenAway = req(bob, { action = "seen", id = a.id })
bob.x = 101
check(u.ann == 2 and u.bob == 1 and u.cal == 0 and u.gus == 0 and bobRow and bobRow.unread == true
    and seenAway.ok == true and unread(bob) == 0 and M.unclaimed("lq-ann") == before.mail,
    "LQ-18: the owner and remaining supporters have an unread result, one who took the support back does not; seen clears it away from a terminal; no letter is sent")

-- LQ-19: deny with a reason, seven days' cooldown, and pending never expires
local c3 = ref(3)
local denyRev = Codec.ruleRev()
local deniedR = adm(boss, { action = "deny", cases = { c3 }, ruleRev = denyRev, reason = "supply" })
local d3 = caseOf(c3.id)
check(deniedR.ok == true and d3.status == "denied" and d3.reason == "supply" and d3.retryAt == d3.closedAt + 7 * DAY
    and Codec.ruleRev() == denyRev and Codec.check(instanceItem(T(3))) ~= true,
    "LQ-19: a denial records its reason and a retry time seven days on, and leaves the whitelist alone")
local cool = apply(gus, T(3))
advance(7 * DAY - 60000)
for _ = 1, 3 do fire("OnTickEvenPaused") end
local stillCool = apply(gus, T(3))
advance(61000)
local again = apply(gus, T(3))
check(cool.ok == false and cool.error == "cooldown" and stillCool.error == "cooldown"
    and again.ok == true and again.id ~= c3.id and R.latest(T(3)).status == "pending" and R.latest(T(4)).status == "pending",
    "LQ-20: the same type cannot be filed again until the retry time; an untouched pending case is still pending after a week")
local tabs = adm(reader, { action = "list", tab = "denied" })
local done = adm(reader, { action = "list", tab = "done" })
check(tabs.total == 1 and tabs.items[1].id == c3.id and tabs.items[1].reason == "supply" and tabs.items[1].retryAt == d3.retryAt
    and done.total == 3 and done.counts.allowed == 2 and done.counts.denied == 1,
    "LQ-21: the denied tab shows the reason and retry time; done holds every closed case")

-- LQ-22: a host rule closes the cases it decides
assert(cmd(boss, "admin.whitelist", { action = "set", fullType = T(5), mode = "exclude" }).ok)
assert(V.blockItemType(T(6), "LqMod"))
R.info(true)   -- a MOD block leaves the whitelist hash as it was: force the recheck
local c5, c6 = R.latest(T(5)), R.latest(T(6))
check(c5.status == "blocked" and c5.reason == "blocked" and c5.source == "rules" and c6.status == "blocked" and c6.source == "rules"
    and R.latest(T(4)).status == "pending",
    "LQ-22: an excluded or MOD-blocked type closes its pending case as blocked by the rules; other cases stay")

-- LQ-23: category batches go through whole or not at all
local wl = function(p, args)
    args.action = "batch"
    return cmd(p, "admin.whitelist", args)
end
local wlRev = Codec.ruleRev()
local bRo = wl(reader, { categories = { "Communications" }, allowed = true, ruleRev = wlRev })
local bStaleRev = wl(boss, { categories = { "Communications" }, allowed = true, ruleRev = wlRev .. "x" })
local bPart = wl(boss, { categories = { "Communications", "LqSights" }, allowed = true, ruleRev = wlRev })
local bUnknown = wl(boss, { categories = { "Communications", "NoSuchCategory" }, allowed = true, ruleRev = wlRev })
local bRing = wl(boss, { categories = { "Communications", "Key Ring" }, allowed = true, ruleRev = wlRev })
local bVeiled = wl(boss, { categories = { "Communications", "LqVeiled" }, allowed = true, ruleRev = wlRev })
local bExtra = wl(boss, { categories = { "Communications" }, allowed = true, ruleRev = wlRev, types = { T(4) } })
local bHoles = wl(boss, { categories = { [1] = "Communications", [3] = "Tool" }, allowed = true, ruleRev = wlRev })
local bNoRev = wl(boss, { categories = { "Communications" }, allowed = true })
check(bRo.ok == false and bRo.error == "forbidden" and bRo.batch == nil and bStaleRev.error == "whitelist_stale"
    and bPart.error == "not_eligible" and bUnknown.error == "not_eligible" and bRing.error == "not_eligible"
    and bVeiled.error == "not_eligible" and bExtra.error == "invalid_args" and bHoles.error == "invalid_args" and bNoRev.error == "invalid_args"
    and Codec.ruleRev() == wlRev and Codec.check(instanceItem(T(4))) ~= true and R.latest(T(4)).status == "pending",
    "LQ-23: a read-only, stale, malformed or extra-field batch, or one with a weapon-part, unscanned or unrecognised category, refuses the whole batch")
local function heldReason(reply, category)
    for k, v in pairs(reply.batch and reply.batch.held or {}) do
        if k == category then return type(v) == "table" and v.reason or v end
        if type(v) == "table" and v.category == category then return v.reason end
    end
    return nil
end
local listedCats = {}
for _, c in ipairs(bPart.batch and bPart.batch.categories or {}) do listedCats[type(c) == "table" and c.category or c] = true end
local goneOpen = wl(boss, { categories = { "LqGone" }, allowed = true, ruleRev = Codec.ruleRev() })
local goneClose = wl(boss, { categories = { "LqGone" }, allowed = false, ruleRev = Codec.ruleRev() })
local heldRev = Codec.ruleRev()
local heldClose = wl(boss, { categories = { "LqSights", "Key Ring" }, allowed = false, ruleRev = heldRev })
check(heldReason(bPart, "LqSights") == "weapon_part" and heldReason(bPart, "Key Ring") == "unknown"
    and heldReason(bPart, "LqVeiled") == "weapon_part" and listedCats.Communications == true and listedCats.LqSights == nil
    and goneOpen.error == "not_eligible" and goneClose.ok == true and goneClose.ruleRev == heldRev
    and heldClose.ok == true and Codec.ruleRev() == heldRev,
    "LQ-23b: the batch view holds weapon-part (hidden ones too) and unrecognised categories; a vanished category can only be closed; closing closed ones writes nothing")
local closeTool = wl(boss, { categories = { "Tool" }, allowed = false, ruleRev = Codec.ruleRev() })
check(closeTool.ok == true and Codec.check(instanceItem("Base.Hammer")) ~= true and Codec.check(instanceItem(T(1))) == true
    and select(3, Codec.check(instanceItem(T(5)))) == "excluded",
    "LQ-24: closing a category keeps the single types allowed and the exclusions")
local openBoth = wl(boss, { categories = { "Communications", "Tool" }, allowed = true, ruleRev = Codec.ruleRev() })
R.info()
local c4 = R.latest(T(4))
check(openBoth.ok == true and Codec.check(instanceItem("Base.Hammer")) == true and Codec.check(instanceItem(T(4))) == true
    and c4.status == "allowed" and c4.source == "rules" and c4.reason == nil and select(3, Codec.check(instanceItem(T(5)))) == "excluded"
    and R.latest(T(5)).status == "blocked" and R.info().pending == 0,
    "LQ-25: opening the category closes its pending cases as allowed by the rules; an excluded type stays excluded")
assert(wl(boss, { categories = { "Communications" }, allowed = false, ruleRev = Codec.ruleRev() }).ok)

do
    local reopened = apply(ann, T(4))
    local latest = req(bob, { tab = "latest", fullType = T(4) })
    check(reopened.ok and latest.total == 1 and latest.items[1].id == reopened.id and latest.items[1].status == "pending"
        and latest.items[1].id ~= c4.id and caseOf(c4.id).status == "allowed", "LQ-34: a category closes again; a new case supersedes the old result")
    local find = ScriptManager.instance.FindItem
    ScriptManager.instance.FindItem = function(self, name)
        if name == T(4) then return end
        return find(self, name)
    end
    R.info(true)
    local kept = caseOf(reopened.id).status == "pending"
    ScriptManager.instance.FindItem = function(self, name)
        local item = find(self, name)
        if name == T(4) then item.isItemType = function() end end
        return item
    end
    R.info(true)
    check(kept and caseOf(reopened.id).status == "pending" and not Codec.requestableType(T(4)),
        "LQ-35: a zero-result lookup or script flag neither allows an item nor discards the case")
    ScriptManager.instance.FindItem = find
    local def = knownItems[T(4)]
    knownItems[T(4)] = nil
    R.info(true)
    knownItems[T(4)] = def
    check(caseOf(reopened.id).status == "blocked" and Codec.requestableType(T(4)), "LQ-36: a confirmed missing mod closes the case; a restored definition is requestable again")

    local unresolved = apply(ann, T(4))
    local pick, rev = ref(4), Codec.ruleRev()
    ScriptManager.instance.FindItem = function(self, name)
        if name == T(4) then return end
        return find(self, name)
    end
    local rejected = adm(boss, { action = "allow", cases = { pick }, ruleRev = rev })
    local dismissed = adm(boss, { action = "deny", cases = { pick }, ruleRev = rev, reason = "compatibility" })
    ScriptManager.instance.FindItem = find
    check(unresolved.ok and rejected.error == "case_stale" and dismissed.ok and caseOf(unresolved.id).status == "denied"
        and Codec.ruleRev() == rev and Codec.requestableType(T(4)),
        "LQ-37: a reviewer can decline an unreadable definition but cannot grant it listing access")
end

-- LQ-26: the cases live in their own file: a restart reads them, a world rollback does not undo them
local countBefore = #allCases()
R.flushSeen()   -- seen marks are written in batches by the exchange tick; a restart only keeps written ones
ctx.store()[EC.MODDATA_KEY] = savedWorld
advance(1000)
fire("OnServerStarted")
local fresh = apply(gus, T(23))
local unique = true
for _, c in ipairs(R.cases()) do if c.id == fresh.id and c.fullType ~= T(23) then unique = false end end
check(caseOf(a.id).status == "allowed" and caseOf(c3.id).status == "denied" and #allCases() == countBefore + 1 and fresh.ok == true
    and unique and Codec.check(instanceItem(T(1))) == true and R.info().enabled == true and caseOf(a.id).seen["lq-bob"] == true and caseOf(a.id).seen["lq-ann"] == nil,
    "LQ-26: after a restart on an older world save every decision and seen mark is still there, the switch is still on and a new case gets a new id")

-- LQ-27: an unreadable cases file is not an empty one
local saved = copy(ctx.files()[CASES_FILE].lines)
ctx.files()[CASES_FILE].lines = { "{" }
R.init()
local broken = apply(gus, T(24))
local _, rowsBroken = candidates(gus)
local deskBroken = adm(boss, { action = "list" })
check(R.info().error == "read_failed" and broken.ok == false and broken.error == "read_failed" and R.latest(T(24)) == nil
    and rowsBroken[T(24)].requestable ~= true and deskBroken.ok == false and deskBroken.error == "read_failed",
    "LQ-27: an unreadable cases file refuses new requests and the desk with read_failed and hides the entry")
ctx.files()[CASES_FILE].lines = saved
R.init()
check(R.info().error == nil and #allCases() == countBefore + 1,
    "LQ-27b: the same file read again later brings every case back")

-- LQ-28: a case the server could not write is not filed; only a leftover pending write stops intake
local realWriter = getFileWriter
getFileWriter = function(path, ...)
    if string.find(path, "listing-private", 1, true) then return nil end
    return realWriter(path, ...)
end
local linesBefore = EC.jsonEncode(ctx.files()[CASES_FILE].lines)
local unwritten = apply(gus, T(24))
getFileWriter = realWriter
local untouched = EC.jsonEncode(ctx.files()[CASES_FILE].lines) == linesBefore
local retried = apply(gus, T(24))
local PENDING_FILE = CASES_FILE .. ".pending.json"
ctx.files()[PENDING_FILE] = { lines = { "previous-lines=1" }, opens = 0 }
local residue = apply(gus, T(31))
local residueInfo = R.info()
ctx.files()[PENDING_FILE] = nil
R.init()
check(unwritten.ok == false and unwritten.error == "file_write_failed" and untouched and retried.ok == true
    and R.latest(T(24)).id == retried.id and residue.ok == false and R.latest(T(31)) == nil and residueInfo.error == "read_failed"
    and R.info().error == nil and #allCases() == countBefore + 2,
    "LQ-28: a write that never opened leaves the file as it was and the request can be sent again; a leftover pending write stops intake")

-- LQ-29: the picker offers the request and shows a filed one
local candOn, rowsOn = candidates(fay)
give(fay, T(25))
candOn, rowsOn = candidates(fay)
local browse = cmd(fay, "market.browse", {})
check(candOn.requests and candOn.requests.enabled == true and candOn.requests.mineCount == 0 and rowsOn[T(25)].requestable == true
    and rowsOn[T(25)].application == nil and browse.requests and browse.requests.enabled == true,
    "LQ-29: with intake on, a blocked item offers a request in the picker and the market board carries the entry")
give(fay, T(24))
local _, rowsFiled = candidates(fay)
check(rowsFiled[T(24)].requestable == true and rowsFiled[T(24)].application and rowsFiled[T(24)].application.id == retried.id
    and rowsFiled[T(24)].application.supporters == 1 and namesNone(rowsFiled[T(24)].application, NAMES),
    "LQ-29b: an item with a pending case shows that case's public row")

-- ===== AI exchange (scripts/test_listing_exchange.lua): intake on, external off, types 25..30 unfiled =====
do
    local run = loadfile("scripts/test_listing_exchange.lua")
    if run == nil then
        check(false, "scripts/test_listing_exchange.lua loads")
    else
        run({ EC = EC, check = check, fire = fire, cmd = cmd, req = req, adm = adm, apply = apply, give = give,
            admin = boss, reader = reader, players = P, types = { T(25), T(26), T(27), T(28), T(29), T(30) },
            now = ctx.now, setNow = ctx.setNow, advance = advance, files = ctx.files, sent = ctx.sent,
            clearSent = ctx.clearSent, store = ctx.store, casesFile = CASES_FILE })
    end
end

ctx.setOnline({})
