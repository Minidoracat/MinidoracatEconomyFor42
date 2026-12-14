-- MinidoracatEconomyFor42 - minimal mailbox (server authority; spec 12 stage C/D, 19.7).
--
-- Money and mailbox entries live in Global ModData and roll back together (rule one). Items
-- cross into the player save only through claim-in (rule two): mailbox entry `claiming` ->
-- rebuild + stamp item modData {mailId, txId, epoch, seq} -> `claimed`, and the letter keeps the
-- anchor of the save that took it (claimSess, claimHours, claimLife; ECRecovery "player
-- sessions"). The anchor is what lets the login reconciliation (rule three) tell "player save
-- older than the claim, redeliver" from "player used the item, do nothing". Nothing in the
-- player's own modData decides it: the client can replace that table wholesale
-- (ObjectModDataPacket.java:25-26, 61), so the claim witness it used to hold is retired.
-- Stamped items whose entry no longer exists are taken back only when S.isRolledBack says the
-- claim itself was rolled back (money came back with the world save); anything older is settled.
-- A letter is built whole before anything is handed over (M.prepare, reused by M.claim): a copy
-- the server cannot create costs the buyer nothing, and a copy it cannot weigh is refused before
-- any money moves instead of being weighed as zero. A failed handover takes back every object of
-- that attempt by identity and then reads the container again - a call that did not throw is not
-- proof of anything - and what the container says is what was delivered: everything back = the
-- entry stays `ready`, everything still in there = a plain `claimed`, and part of it stuck in the
-- backpack is the exception the operator approved (19, 2026-09-11): that confirmed subset is
-- re-stamped onto its own `claimed` child letter (same claim seq, its own anchor) and the parent
-- keeps only the rest as `ready`. A letter the backpack cannot hold whole is claimed by count
-- (2026-09-28): the whole units that fit go through that same split, the rest stays `ready`.
-- Nothing is ever decided by "the player relogged" or "the player
-- died": what was delivered is what this server saw in the container at that moment. Nothing here
-- is network-atomic: the durable pair is the item stamp plus the letter's anchor (and the
-- rollback ledger for a claim the world lost), and the login reconcile is the convergence.
-- Death (rule five, part one): every `claimed` entry of that username becomes `settled` and is
-- never redelivered - the items went with the character (onto the corpse; since 42.21 what was
-- held in the hands drops to the floor, IsoGameCharacter.die -> dropHeldItemsServer).
-- A `ready` entry (the remainder of a split included) is world state and survives the death
-- untouched.
--
-- Engine references (snapshot 42.20.4-20260826):
--   instanceItem(fullType)          LuaManager.java:5610-5620 (A7: InventoryItemFactory is not a global)
--   inv:AddItem + sendAddItemsToContainer  ItemContainer.java:458 ; LuaManager.java:12316,
--                                   GameServer.java:2407 (A8: the send only ships the packet)
--   inv:hasRoomFor(chr, weight)     ItemContainer.java:233-237
--   inv:getFreeCapacity(chr) / getEffectiveCapacity(chr)  ItemContainer.java:268-270 / 195-208
--                                   (capacity 50 by default, :87; traits scale it)
--   item:getModData()               InventoryItem.java:433-437 (saved with the item, :1695-1696)
--   player:getModData()/transmitModData  saved with the player blob (A9/A10)
--   OnCharacterDeath                IsoGameCharacter.java:4866-4867 (OnPlayerDeath never fires here)

if not MinidoracatEconomy or not MinidoracatEconomy.Terminal then
    require "MinidoracatEconomy/ECTerminal"
end
if not MinidoracatEconomy or not MinidoracatEconomy.Recovery then
    require "MinidoracatEconomy/ECRecovery"
end
if not MinidoracatEconomy or not MinidoracatEconomy.RecoveryJournal then
    require "MinidoracatEconomy/ECRecoveryJournal"
end
require "MinidoracatEconomy/ECBoardDelivery"
local EC = MinidoracatEconomy
local S = EC and EC.Server
local L = EC and EC.Ledger
local X = EC and EC.Export
local T = EC and EC.Terminal
local R = EC and EC.Recovery
local B = S and S.BoardDelivery
if not S or not S.AUTHORITY or not L or not X or not T or not R then
    return
end

EC.Mailbox = EC.Mailbox or {}
local M = EC.Mailbox

-- per-account slots come from the sandbox (MailboxPerAccount, default 50): M.capacity()
M.GLOBAL_MAX = 10000         -- unclaimed entries server-wide
M.ITEMS_MAX = 100            -- items per entry
M.CLAIMED_TTL_MS = 24 * 3600000
M.LIST_MAX = 60
M.PRUNE_EVERY_MS = 60000
M.CLAIM_ALL_IDS_MAX = 60      -- ids one mail.claimAll may carry (the client's page is LIST_MAX)
M.CLAIM_ALL_ENTRIES_MAX = 20  -- entries looked at per call
M.CLAIM_ALL_ITEMS_MAX = 200  -- items prepared per call (a letter that failed spent its share too)

local md = nil
local lastPrune = 0

-- ---------- state ----------

-- A mailbox belongs to an account: any login name of it opens the same box (S.accountOf).
local function owner(username, create)
    username = S.accountOf(username)
    local o = md.mailbox.byOwner[username]
    if not o and create then
        o = { entries = {}, unclaimed = 0 }
        md.mailbox.byOwner[username] = o
    end
    return o
end

-- The boxes of every name sharing this account (S.groupOf: its merged names and, through the
-- identity module, the other logins of its SteamID), the account's own first. A letter a login
-- claimed follows that login's evidence wherever it stands: a world rollback with merging turned
-- off since puts a letter the account claimed back under its alias (see M.reconcile).
local function groupBoxes(account)
    local out, seen = {}, {}
    for _, name in ipairs(S.groupOf(account)) do
        local box = md.mailbox.byOwner[name]
        if box and not seen[box] then seen[box] = true; out[#out + 1] = box end
    end
    return out
end

function M.unclaimed(username)
    local o = owner(username, false)
    return o and o.unclaimed or 0
end

-- One letter by owner and id, for the recovery core: it marks the letters a committed transfer
-- consumed and reads their state when it judges the source of a unit. The live entry, not a
-- copy - the caller writes on it. A stamp in a player save keeps the owner it was written with,
-- so a letter not in that account's box is looked for in the boxes of every name sharing the
-- account (S.groupOf); two of them holding the id is an ambiguity and answers nil.
function M.entryOf(username, mailId)
    if type(mailId) ~= "string" then return nil end
    local o = owner(username, false)
    local found = o and o.entries[mailId] or nil
    if found then return found end
    for _, name in ipairs(S.groupOf(username)) do
        local g = md.mailbox.byOwner[name]
        local entry = g and g.entries[mailId] or nil
        if entry and entry ~= found then
            if found then return nil end
            found = entry
        end
    end
    return found
end

-- One letter by id when the holder is not known. A generation zero delivery stamp never carried
-- an owner, so the recovery core cannot ask entryOf for it; only a globally unique id answers
-- here, because two accounts holding the same id is not an owner, it is an ambiguity (returned
-- as such, so a caller can refuse instead of picking one). The mailbox is bounded and the caller
-- caches per letter: this never runs per item.
function M.findEntry(mailId)
    if type(mailId) ~= "string" or mailId == "" then return nil, "missing" end
    local found = nil
    for _, o in pairs(md.mailbox.byOwner) do
        local entry = o.entries[mailId]
        if entry then
            if found then return nil, "ambiguous" end
            found = entry
        end
    end
    if not found then return nil, "missing" end
    return found
end

-- ---------- account merge (ECMerge) ----------

-- A letter an account merge may move: ready and never touched - no delivery history (claim
-- seq, split parent or child, units a transfer consumed, their proofs) and not a generation
-- zero letter. Anything else stays with the save that knows its history (design 5, 9-1).
local function movable(entry, parents)
    return type(entry) == "table" and entry.state == "ready" and entry.gen0 ~= true
        and entry.claimSeq == nil and entry.parentMailId == nil and entry.outProof == nil
        and not (type(entry.outUnits) == "table" and EC.countKeys(entry.outUnits) > 0)
        and not parents[entry.id]
end

local function parentsIn(o)
    local parents = {}
    for _, entry in pairs(o.entries) do
        if type(entry) == "table" and type(entry.parentMailId) == "string" then parents[entry.parentMailId] = true end
    end
    return parents
end

-- mail_pending while the name's box holds any letter that is not movable: claiming, claimed or
-- settled (their TTL clears them), a partial delivery or a generation zero letter (claimed out
-- by that login).
function M.mergeBlocker(name)
    local o = md.mailbox.byOwner[name]
    if o == nil then return nil end
    local parents = parentsIn(o)
    for _, entry in pairs(o.entries) do
        if not movable(entry, parents) then return "mail_pending" end
    end
    return nil
end

-- Moves every movable letter of `alias` into the box of `into`, rewriting its owner; the
-- server-wide count stays the same. Returns the ids moved. Safe to run again.
function M.mergeAccount(alias, into)
    local o = md.mailbox.byOwner[alias]
    if o == nil then return {} end
    local target = md.mailbox.byOwner[into]
    if target == nil then
        target = { entries = {}, unclaimed = 0 }
        md.mailbox.byOwner[into] = target
    end
    local parents, moved = parentsIn(o), {}
    for id, entry in pairs(o.entries) do
        if movable(entry, parents) and target.entries[id] == nil then moved[#moved + 1] = id end
    end
    EC.sortSafe(moved, function(a, b) return a < b end)
    for _, id in ipairs(moved) do
        local entry = o.entries[id]
        o.entries[id], target.entries[id] = nil, entry
        entry.owner = into
        o.unclaimed = math.max(0, o.unclaimed - 1)
        target.unclaimed = target.unclaimed + 1
    end
    if EC.countKeys(o.entries) == 0 then md.mailbox.byOwner[alias] = nil end
    return moved
end

-- Slots per account (sandbox MailboxPerAccount). A slot is taken by an unclaimed mailbox entry,
-- an active market listing, an active auction or an open buy order (each turns into at most one
-- mailbox entry when it comes back, so a return never needs a free slot and the count never
-- overshoots).
function M.capacity()
    return EC.sandbox("MailboxPerAccount", 50)
end

-- Held slots that are not mailbox entries: active market listings, active auctions and open buy
-- orders. They are counted apart (a screenshot of 1 waiting + 3 listings + 2 auctions is 6 of 50
-- held, not 6 letters), so the client can name each kind instead of one "listings" lump.
local function escrowCounts(username)
    local Mk, Au, Wd = S.Market, S.Auction, S.Wanted
    local listings = (Mk and Mk.ownerCount) and Mk.ownerCount(username) or 0
    local auctions = (Au and Au.ownerCount) and Au.ownerCount(username) or 0
    local wanted = (Wd and Wd.ownerCount) and Wd.ownerCount(username) or 0
    return listings, auctions, wanted
end

function M.used(username)
    local listings, auctions, wanted = escrowCounts(username)
    return M.unclaimed(username) + listings + auctions + wanted
end

function M.hasFreeSlot(username)
    return M.used(username) < M.capacity() and md.mailbox.unclaimed < M.GLOBAL_MAX
end

-- What the client shows next to the mailbox count.
function M.usage(username)
    local listings, auctions, wanted = escrowCounts(username)
    local unclaimed = M.unclaimed(username)
    return { unclaimed = unclaimed, marketListings = listings, auctions = auctions, wanted = wanted,
        used = unclaimed + listings + auctions + wanted, capacity = M.capacity() }
end

-- fields = { kind, item, qty, txId, price?, snapshot?, listingId?, parentMailId?, units?, seller? }. A
-- snapshot entry rebuilds `qty` copies through ECCodec; without one the entry is `qty` fresh
-- items of `item` (system shop). Caller checked hasFreeSlot (or is a system return allowed past
-- the cap); this never fails.
-- `units` are the letter's unit tokens: one stable name per physical unit, minted here and kept
-- by that unit through every rebuild, redelivery and split. A native item id is a locator, not
-- an identity (Codec.rebuild mints new objects and an id can come back on another one), so the
-- token is what the recovery core matches on. A split child inherits the exact tokens of the
-- subset it took, which is why a rolled-back child can ask the parent for that very unit.
-- `seller` is the account on the other side of a real trade (the market listing's owner, the
-- auction's seller), written from the server's own record of the deal and from nowhere else. A
-- letter with no third party - a shop purchase, a return, anything written before this field -
-- simply has none: it is never guessed from a listing that is already gone.
function M.add(username, fields, ...)
    local restoredId = ...
    username = S.accountOf(username)
    local o = owner(username, true)
    local id = restoredId or S.newId()
    if restoredId then
        if type(restoredId) ~= "string" or not EC.parseId(restoredId) then return nil, "recovery_unverified" end
        local existing = o.entries[id]
        if existing then
            if existing.item == fields.item and existing.listingId == fields.listingId then return existing end
            return nil, "recovery_conflict"
        end
    end
    local qty = math.max(0, tonumber(fields.qty) or 0)
    local units = {}
    if type(fields.units) == "table" then
        for _, t in ipairs(fields.units) do
            if type(t) == "string" then units[#units + 1] = t end
        end
    end
    for i = #units + 1, qty do units[i] = id .. "#" .. tostring(i) end
    local seller = type(fields.seller) == "string" and fields.seller ~= "" and fields.seller or nil
    local entry = {
        id = id, owner = username, kind = fields.kind, item = fields.item, qty = fields.qty,
        txId = fields.txId, price = fields.price, currency = fields.currency, seller = seller,
        -- every letter this build writes is a current-schema letter, including one whose
        -- currency is not known (a return from a held record): without the mark, the next read
        -- would take that missing currency for the single-currency era and invent one
        tradeSchema = L.TRADE_SCHEMA,
        snapshot = fields.snapshot, listingId = fields.listingId,
        parentMailId = fields.parentMailId, units = units, state = "ready", at = EC.now(),
    }
    o.entries[id] = entry
    o.unclaimed = o.unclaimed + 1
    md.mailbox.unclaimed = md.mailbox.unclaimed + 1
    return entry
end

-- The letter's unit tokens. A letter written before tokens existed gets them minted here,
-- appended and never renumbered: old data keeps its meaning and gains a name.
local function letterUnits(entry)
    if type(entry.units) ~= "table" then entry.units = {} end
    local qty = math.max(0, tonumber(entry.qty) or 0)
    for i = #entry.units + 1, qty do entry.units[i] = entry.id .. "#" .. tostring(i) end
    return entry.units
end

-- The tokens this letter still owes: its own, minus the ones a committed transfer already took
-- out of it (entry.outUnits[token], written by the recovery core when an operation commits).
-- This is the exact remainder a redelivery hands over - never a count.
local function availableUnits(entry)
    local out = {}
    local taken = type(entry.outUnits) == "table" and entry.outUnits or nil
    for _, t in ipairs(letterUnits(entry)) do
        if not (taken and taken[t] ~= nil) then out[#out + 1] = t end
    end
    return out
end

-- The states that still hold a slot.
local function counted(state)
    return state == "ready" or state == "claiming"
end

local function settle(o, entry, state, ms)
    if counted(entry.state) then
        o.unclaimed = math.max(0, o.unclaimed - 1)
        md.mailbox.unclaimed = math.max(0, md.mailbox.unclaimed - 1)
    end
    entry.state = state
    entry.claimedAt = ms
end

local function reopen(o, entry)
    if not counted(entry.state) then
        o.unclaimed = o.unclaimed + 1
        md.mailbox.unclaimed = md.mailbox.unclaimed + 1
    end
    entry.state = "ready"
    entry.qty = #availableUnits(entry)
    entry.claimedAt = nil
    entry.claimHours, entry.claimSess, entry.claimLife, entry.lifeBreak = nil, nil, nil, nil
    entry.claimEpoch, entry.brkE, entry.brkS = nil, nil, nil
    entry.proof = nil
end

-- The claim point a proof gives its letter, a seq of this process: once this world saves the
-- proof, the objects moved onto it (anchorProven) read "survived", where the stamps they came with
-- name a claim the rollback forgot. `c` is the letter's claim seq at that moment: any later
-- delivery of the letter issues a new one, and from then on the proof no longer speaks for what
-- is in hand.
local function noteProof(entry)
    entry.proof = { e = md.meta.epoch, s = S.nextSeq(), c = entry.claimSeq or false }
end

-- Evidence the save carries that the world lost it (a stamp on an object in that backpack).
-- `login` is the login name whose save proved the claim: the letter remembers which save took it
-- (entry.claimLogin), so only that save's absence of evidence can ever redeliver it. The entry is
-- the live one, found in the account's group (M.entryOf), and marked where it stands.
local function acceptClaimProof(entry, ms, login, player)
    local o = md.mailbox.byOwner[entry.owner]
    if not counted(entry.state) or not o or o.entries[entry.id] ~= entry then return false end
    settle(o, entry, "claimed", ms)
    entry.claimLogin = login
    R.anchorClaim(entry, player, login, true)
    noteProof(entry)
    return true
end

-- The save a claimed letter went to: claimLogin, or the owner for a letter claimed before the
-- field existed (one login per account then).
local function claimedBy(entry)
    return entry.claimLogin or entry.owner
end

-- Entries still holding a slot, newest first (client view). `weight` is the script estimate of
-- one copy, so the client can size the delivery before asking for it. Every listed letter is
-- claimable: a handover either delivers it, leaves it exactly where it was, or splits off the
-- part this server confirmed into its own claimed child (see deliver). There is no locked row.
-- `state` is the item preview of a letter that carries a snapshot (Codec.preview), else nil.
function M.list(username)
    local out = {}
    local o = owner(username, false)
    if not o then return out end
    for _, e in pairs(o.entries) do
        if counted(e.state) then
            out[#out + 1] = { id = e.id, kind = e.kind, item = e.item, qty = #availableUnits(e), price = e.price,
                currency = e.currency, seller = e.seller, txId = e.txId, at = e.at,
                state = type(e.snapshot) == "table" and S.Codec and S.Codec.preview(e.snapshot) or nil,
                claimable = true, weight = (S.Codec and S.Codec.uniqueWeight(e.snapshot)) or M.scriptWeight(e.item) }
        end
    end
    EC.sortSafe(out, function(a, b) return a.at > b.at end)
    while #out > M.LIST_MAX do table.remove(out) end
    return out
end

-- ---------- player side (witness + stamps) ----------

function M.findTopLevel(inv, itemId)
    local found = nil
    pcall(function() found = inv:getItemWithID(itemId) end)
    if not found then return nil end
    -- top level only: the item must be directly in the backpack (bags are not scanned by the picker)
    local ok, items = pcall(function() return inv:getItems() end)
    if not ok or not items then return nil end
    for i = 0, items:size() - 1 do
        if items:get(i) == found then return found end
    end
    return nil
end

-- A weight this server cannot read is nil, never 0: a zero makes any lot "fit", and a letter
-- would then be paid for and pushed into a backpack on an invented number. A NaN or a negative
-- is the same non-answer as a throw.
local function finiteWeight(w)
    return type(w) == "number" and w >= 0 and w < math.huge
end

function M.itemWeight(item)
    local ok, w = pcall(function() return item:getUnequippedWeight() end)
    if ok and finiteWeight(w) then return w end
    local ok2, w2 = pcall(function() return item:getActualWeight() end)
    if ok2 and finiteWeight(w2) then return w2 end
    return nil
end

-- Weight of one copy, cached per fullType: this is the estimate the mailbox rows, the shop
-- catalog and the market/auction views carry, so a view never builds items. The script knows it
-- (Item.getActualWeight, Item.java:533-535); when it does not, one instance is built once for
-- this fullType and weighed. `false` in the cache = no usable weight (nil to callers).
local scriptWeights = {}
function M.scriptWeight(fullType)
    if type(fullType) ~= "string" or fullType == "" then return nil end
    local cached = scriptWeights[fullType]
    if cached ~= nil then return cached ~= false and cached or nil end
    local w = nil
    pcall(function()
        local script = ScriptManager.instance:FindItem(fullType)
        if script then w = script:getActualWeight() end
    end)
    if not finiteWeight(w) then
        local sample = nil
        pcall(function() sample = instanceItem(fullType) end)
        w = (sample and M.itemWeight(sample)) or false
    end
    scriptWeights[fullType] = w
    return w ~= false and w or nil
end

-- One copy of the letter: the snapshot through ECCodec, a plain SKU through instanceItem.
-- Returns item or nil, error. Nothing but the returned item is touched. Codec.rebuild is where a
-- unique item's mod gets the item (player, ctx) before anything here reads or places it.
local function build(entry, player, ctx)
    if type(entry.snapshot) == "table" and S.Codec then
        return S.Codec.rebuild(entry.snapshot, player, ctx)
    end
    local item = instanceItem(entry.item)
    if not item then return nil, "item_unavailable" end
    return item
end

-- entryLike = { item, qty, snapshot?, kind?, ref?, mail? }: build the whole letter and weigh it
-- without touching the inventory, the mailbox, the seq or the witness. Returns prepared or nil,
-- error. kind / ref / mail name the handover for a unique item's mod (Codec.rebuild ctx), and a
-- unique item weighs at least what its mod says it does with its contents (Codec.uniqueWeight).
-- A prepared letter is private to the synchronous handler that made it: the items are detached
-- engine objects, they are not state, and they are never cached or carried across a request.
-- A purchase prepares before it debits, so an unbuildable letter costs nothing and the same
-- objects are the ones handed over (no second build). An object this server cannot weigh, and a
-- room test the container refuses to answer, are `item_unavailable` right here - before the
-- debit - instead of a `fits` that was decided from a guessed zero.
function M.prepare(player, entryLike)
    if type(entryLike) ~= "table" then return nil, "invalid_args" end
    local inv = player:getInventory()
    if not inv then return nil, "no_inventory" end
    local n = math.max(1, math.min(M.ITEMS_MAX, tonumber(entryLike.qty) or 1))
    local items, weights, total, heaviest = {}, {}, 0, 0
    local ctx, uniqueW = nil, nil
    if type(entryLike.snapshot) == "table" and entryLike.snapshot.unique ~= nil then
        ctx = { kind = entryLike.kind or "mail", ref = entryLike.ref, mail = entryLike.mail, to = S.principal(player) }
        uniqueW = S.Codec and S.Codec.uniqueWeight(entryLike.snapshot)
    end
    for i = 1, n do
        local ok, item, err = pcall(build, entryLike, player, ctx)
        if not ok then
            EC.log("mailbox prepare " .. tostring(entryLike.item) .. " failed: " .. tostring(item))
            return nil, "item_unavailable"
        end
        if not item then return nil, err or "item_unavailable" end
        local w = M.itemWeight(item)
        if w == nil then
            EC.log("mailbox prepare " .. tostring(entryLike.item) .. ": no usable weight")
            return nil, "item_unavailable"
        end
        if uniqueW and uniqueW > w then w = uniqueW end
        items[i], weights[i] = item, w
        total = total + w
        if w > heaviest then heaviest = w end
    end
    local okRoom, room = pcall(function() return inv:hasRoomFor(player, total) end)
    if not okRoom or type(room) ~= "boolean" then
        EC.log("mailbox prepare " .. tostring(entryLike.item) .. ": hasRoomFor gave no answer")
        return nil, "item_unavailable"
    end
    -- A force-drop heavy item is carried in both hands, never by backpack room (R.isHeavy): one
    -- unit per claim, and hands already on one take nothing more (deliver, hands_full).
    local heavy = R.isHeavy(items[1])
    if heavy then room = n == 1 and R.heldHeavy(player) == nil end
    return { item = entryLike.item, qty = n, items = items, weights = weights, totalWeight = total,
        unitWeight = heaviest, fits = room, heavy = heavy or nil }
end

-- The room numbers a player can act on: what one unit weighs, what is free in the main inventory
-- right now (ItemContainer.getFreeCapacity, ItemContainer.java:268-270 - the same effective
-- capacity and weight hasRoomFor compares, :233-264) and the most that inventory holds when empty
-- (getEffectiveCapacity, :195-208: 50 by default, traits move it). `needWeight` is what has to be
-- freed for `wanted` more weight to fit. A reading the engine does not give is left out, never
-- guessed. `heavy` = a letter carried in the hands (M.prepare): the client names the hands, not
-- the weights.
function M.roomFields(out, player, unitWeight, ...)
    local wanted, heavy = ...
    out.unitWeight = unitWeight
    if heavy then out.heavy = true end
    local ok, free, cap = pcall(function()
        local inv = player:getInventory()
        return inv:getFreeCapacity(player), inv:getEffectiveCapacity(player)
    end)
    if ok and finiteWeight(free) then
        out.freeCapacity = free
        if finiteWeight(wanted) then out.needWeight = math.max(0, wanted - free) end
    end
    if ok and finiteWeight(cap) then out.capacity = cap end
    return out
end

-- Native identity membership is the postcondition (ItemContainer.java:630-632). Only the
-- attempted objects are considered; an id collision must never remove the older object.
local function removeAll(inv, items)
    local kept = {}
    for _, obj in ipairs(items) do
        if inv:contains(obj) then
            pcall(function() inv:Remove(obj) end)
            if inv:contains(obj) then
                kept[#kept + 1] = obj
            else
                sendRemoveItemFromContainer(inv, obj)
            end
        end
    end
    return kept
end

local function sendItems(inv, items)
    local list = ArrayList.new()
    for _, item in ipairs(items) do list:add(item) end
    local ok, err = pcall(sendAddItemsToContainer, inv, list)
    if not ok then EC.log("mailbox item notification failed: " .. tostring(err)) end
end

-- Hands. sendEquip ships what the server's hands hold (LuaManager.java:4313-4316); the client
-- must already have the object it names, so it always goes after the add packet and before the
-- remove packet - the order of ISTakeGenerator.complete and ISUnequipAction.complete.
local function sendHands(player)
    local ok, err = pcall(sendEquip, player)
    if not ok then EC.log("mailbox equip notification failed: " .. tostring(err)) end
end

-- Which of `items` this player holds: { item, primary, secondary } per held object.
local function heldOf(player, items)
    local held = {}
    pcall(function()
        local a, b = player:getPrimaryHandItem(), player:getSecondaryHandItem()
        for _, item in ipairs(items) do
            if item == a or item == b then held[#held + 1] = { item = item, primary = item == a, secondary = item == b } end
        end
    end)
    return held
end

-- An older copy of a transferred item is taken back with the parts its transfer moved inside it
-- (R.travelledParts) and gives its holder any other. A receipt that names none: a listing, an
-- auction or an order had left every part with the seller, and a sale to the system took them
-- with the item. One handed back without its parts (R.travelledParts `whole`) goes with them all.
-- false: a part of the holder's did not come off, so the copy must stay.
local function partsBack(item, inv, receipt)
    local stays, whole = R.travelledParts(receipt)
    if whole then return true end
    if stays == nil and type(receipt) == "table" and receipt.kind == "buyback" then return true end
    local _, failed = S.Codec.detachBack(item, inv, stays or {})
    return failed == 0
end

-- Empty the hands holding any of `items` and tell the client once, before they are removed
-- (ItemContainer.Remove empties them on the server only, ItemContainer.java:2036-2039). Returns
-- what was held, for restoreHands when the removal does not happen. `early`: the client hears it
-- once it can be addressed (S.afterPlaced).
local function releaseHands(player, items, early)
    local held = heldOf(player, items)
    if #held == 0 then return held end
    for _, h in ipairs(held) do pcall(function() player:removeFromHands(h.item) end) end
    if early then S.afterPlaced(player, function() sendHands(player) end) else sendHands(player) end
    return held
end

-- Put `held` objects the main inventory holds back into their hands; the client is told unless
-- `quiet` (a caller that has not sent it the object yet tells it afterwards).
local function restoreHands(player, held, quiet)
    local inv, back = player:getInventory(), false
    for _, h in ipairs(held) do
        pcall(function()
            if not inv:contains(h.item) then return end
            if h.primary then player:setPrimaryHandItem(h.item) end
            if h.secondary then player:setSecondaryHandItem(h.item) end
            back = true
        end)
    end
    if back and not quiet then sendHands(player) end
end

-- A heavy object the server just put (back) into the main inventory goes into both hands, the
-- only way vanilla carries one (ISEquipHeavyItem.lua:59-86), unless the hands already hold one.
-- `quiet` as in restoreHands.
local function carryHeavy(player, items, quiet)
    if R.heldHeavy(player) ~= nil then return end
    local inv = player:getInventory()
    for _, item in ipairs(items) do
        if R.isHeavy(item) and inv:contains(item) then
            return restoreHands(player, { { item = item, primary = true, secondary = true } }, quiet)
        end
    end
end

-- Stamped items found by the recovery scan (they carry their own container: bags too).
local function removeStamped(rec)
    for _, r in ipairs(rec.items) do
        pcall(function()
            r.container:Remove(r.item)
            sendRemoveItemFromContainer(r.container, r.item)
        end)
    end
end

-- The delivery stamp (protocol 2). It is the only thing that later lets a list-out say where a
-- unit came from: the letter and its owner, the parent letter when this is a split delivery, the
-- record the letter came back from, and the epoch/seq of this claim so a rollback can be judged.
-- A stamp missing any of it is read as "legacy" and is never taken for a source-less native item.
local function stampFor(entry, claimSeq, unit)
    return { mailId = entry.id, unit = unit, txId = entry.txId, epoch = md.meta.epoch, seq = claimSeq,
        owner = entry.owner, parentMailId = entry.parentMailId, srcRef = entry.listingId,
        proto = R.PROTOCOL }
end

-- Hand the letter over. The whole letter is built and weighed before anything is added, AddItem
-- has to give back the very object it was handed, and the container itself is what says whether
-- the objects arrived. When the whole letter does not fit, only as many whole units as the room
-- test accepts are attempted (claim by count, operator decision 2026-09-28): a letter heavier than
-- an empty backpack is still claimable a part at a time, and the rest stays in the letter.
-- Returns one of:
--   { ok = true, qty }              every object of the letter is confirmed in the inventory
--   { ok = false, error }           nothing of this attempt is in the inventory any more
--                                   (backpack_full: not one unit fits; unitWeight rides along;
--                                   hands_full: a heavy letter and the hands already hold one)
--   { ok = false, error, kept }     exactly those objects are in the backpack and the caller
--                                   settles that subset: `fitted` = the room only took that many
--                                   (not yet announced to the client: the split re-stamps, then
--                                   sends), otherwise part of a failed attempt could not be taken
--                                   back
-- A heavy letter (M.prepare `heavy`) hands over one unit per claim whatever the room, into both
-- hands as vanilla takes one (ISTakeGenerator.lua:39-55): the equip is sent here after the add
-- for a whole letter, and by splitDelivered after its send for a part.
-- sendAddItemsToContainer only ships the packet (A8): the durable half is the item stamp plus
-- the claim witness, and the login reconcile is what converges. This is not a network-atomic
-- handover and does not pretend to be one.
local function deliver(player, entry, claimSeq, prepared)
    local inv = player:getInventory()
    if not inv then return { ok = false, error = "no_inventory" } end
    local tokens = availableUnits(entry)
    local n = math.max(1, math.min(M.ITEMS_MAX, entry.qty or 1))
    if #tokens < 1 then return { ok = false, error = "delivery_failed" } end
    if #tokens < n then n = #tokens end
    local letter = prepared
    if letter and (letter.used or letter.qty ~= n or letter.item ~= entry.item or #letter.items ~= n) then letter = nil end
    if not letter then
        local err
        letter, err = M.prepare(player, { item = entry.item, snapshot = entry.snapshot, qty = n,
            kind = entry.kind, ref = entry.listingId or entry.id, mail = entry.id })
        if not letter then return { ok = false, error = err or "item_unavailable" } end
    end
    letter.used = true
    if letter.heavy and R.heldHeavy(player) then
        return { ok = false, error = "hands_full", unitWeight = letter.unitWeight, heavy = true }
    end
    local fit = letter.heavy and 1 or n
    local okRoom, room = true, true
    if not letter.heavy then okRoom, room = pcall(function() return inv:hasRoomFor(player, letter.totalWeight) end) end
    if not okRoom or room ~= true then
        -- the room test is monotonic in weight: the longest prefix of whole units it accepts
        fit = 0
        local sum = 0
        for i = 1, n do
            local okOne, one = pcall(function() return inv:hasRoomFor(player, sum + letter.weights[i]) end)
            if not okOne or one ~= true then break end
            sum, fit = sum + letter.weights[i], i
        end
        if fit < 1 then return { ok = false, error = "backpack_full", unitWeight = letter.unitWeight } end
    end
    local items = {}
    for i = 1, fit do items[i] = letter.items[i] end
    local list = ArrayList.new()
    local ok, perr = pcall(function()
        for i = 1, fit do
            items[i]:getModData()[EC.PLAYER_MODDATA_KEY] = stampFor(entry, claimSeq, tokens[i])
            if items[i]:getFullType() == B.TYPE then B.link(items[i], tokens[i]) end
            if inv:AddItem(items[i]) ~= items[i] then error("AddItem gave back another object") end
            list:add(items[i])
        end
        if fit == n then sendAddItemsToContainer(inv, list) end
    end)
    if ok then
        local complete = true
        for _, item in ipairs(items) do
            if not inv:contains(item) then complete = false; break end
        end
        if complete and letter.heavy then
            restoreHands(player, { { item = items[1], primary = true, secondary = true } }, fit < n)
        end
        if complete and fit == n then return { ok = true, qty = n, items = items } end
        if complete then
            return { ok = false, error = "delivery_partial", kept = items, fitted = true, unitWeight = letter.unitWeight,
                heavy = letter.heavy }
        end
    end
    EC.log("mailbox deliver " .. tostring(entry.id) .. " incomplete: " .. tostring(perr))
    local kept = removeAll(inv, items)
    if #kept == 0 then return { ok = false, error = "delivery_failed" } end
    if #kept == n then
        sendItems(inv, kept)
        if letter.heavy then carryHeavy(player, kept) end
        return { ok = true, qty = n, forced = true, items = kept }
    end
    -- the part that stayed is announced by splitDelivered, which sends the equip after it
    if letter.heavy then carryHeavy(player, kept, true) end
    return { ok = false, error = "delivery_partial", kept = kept, unitWeight = letter.unitWeight, heavy = letter.heavy }
end

local function anomaly(username, mailId, resolution, extra)
    local fields = { kind = "mailbox", username = username, mailId = mailId, resolution = resolution }
    for k, v in pairs(extra or {}) do fields[k] = v end
    X.emit("ledger.anomaly", fields)
    EC.log("mailbox reconcile " .. username .. " " .. mailId .. " -> " .. resolution)
end

-- ---------- claim-in (rule two) ----------

-- The exception the operator approved (19, 2026-09-11). A handover failed and left part of the
-- letter in the backpack where the take-back could not reach it. That confirmed subset is what
-- was delivered, so it becomes its own `claimed` child letter: the kept objects are re-stamped
-- onto the child's id, the child is anchored under the same claim seq, and the parent keeps
-- only the rest and goes back to `ready`. The subset is settled from objects this server just
-- saw in the container - never from "the player relogged" or "the player died".
-- A claimed entry holds no slot, so the child costs the account nothing and the claimed TTL
-- prunes it. Re-stamping uses the native modData table, not a fallible external write
-- (InventoryItem.java:433-437). Every state change of both letters is done before anything is
-- sent: nothing after the handover may be able to stop it halfway. `inPlace` = the units were
-- already in this save (a reattach), so the child is anchored from that evidence.
local function splitDelivered(player, o, entry, claimSeq, kept, ms, inPlace)
    -- The confirmed objects carry the unit tokens they were handed. The child takes those exact
    -- names with it and the parent stops owing them, so a rollback that loses the child asks the
    -- parent for that very unit instead of guessing from a count.
    local tokens, byToken, inherited = {}, {}, true
    for i, obj in ipairs(kept) do
        local stamp = R.stampOf(obj)
        local t = stamp and type(stamp.unit) == "string" and stamp.unit or nil
        tokens[i] = t
        if t then byToken[t] = true else inherited = false end
    end
    local child = M.add(entry.owner, { kind = entry.kind, item = entry.item, qty = #kept,
        txId = entry.txId, price = entry.price, currency = entry.currency, seller = entry.seller,
        snapshot = entry.snapshot, listingId = entry.listingId,
        parentMailId = entry.id, units = inherited and tokens or nil })
    for i, obj in ipairs(kept) do
        obj:getModData()[EC.PLAYER_MODDATA_KEY] = stampFor(child, claimSeq, child.units[i])
    end
    local login = S.login(player)
    settle(o, child, "claimed", ms)
    child.claimLogin = login
    child.claimSeq = claimSeq
    R.anchorClaim(child, player, login, inPlace == true)
    if not inPlace then B.record(child, kept) end
    local left = {}
    for _, t in ipairs(letterUnits(entry)) do
        if not byToken[t] then left[#left + 1] = t end
    end
    entry.units, entry.qty = left, #left
    entry.qty = #availableUnits(entry)
    reopen(o, entry)
    if inPlace then
        for _, item in ipairs(kept) do S.syncItem(player, item) end
    else
        sendItems(player:getInventory(), kept)
        -- a heavy unit deliver put in the hands: the client hears the equip after it has the unit
        if #heldOf(player, kept) > 0 then sendHands(player) end
    end
    return child
end

-- A claim of this letter - or of a split child cut from it (rec.p) - that the world lost, made by
-- any login of this account whose save has not judged it yet. Merged logins share one mailbox,
-- but a lost claim is judged only by the save of the login that made it (settleLostClaims marks
-- the record judged; a claim a later harvest adds clears the mark). Until then that save may hold
-- the items, so no login of the group takes the letter. A record whose claims are all excluded
-- proves the letter is owed; records age out with their epoch (harvestLedger). Cheap: one small
-- table per login of the group. Returns the login that has to be seen first, or nil.
local function lostClaimPending(login, mailId)
    for _, name in ipairs(S.groupOf(login)) do
        for key, rec in pairs(R.lostClaims(name, false) or {}) do
            if type(rec) == "table" and not rec.judged and (key == mailId or rec.p == mailId) then
                if rec.over then return name end
                for _, c in pairs(type(rec.claims) == "table" and rec.claims or {}) do
                    if type(c) == "table" and not c.excluded then return name end
                end
            end
        end
    end
    return nil
end

-- Returns { ok = true, mailId, item, qty, deliveredQty, remainingQty } or
-- { ok = false, error, deliveredQty, remainingQty, childMailId? } plus, when the room decided it
-- (backpack_full, hands_full, or a delivery_partial that took what fit), the numbers the player
-- can act on: unitWeight, freeCapacity, capacity and needWeight - for backpack_full what one more
-- unit needs, for delivery_partial what the rest of the letter needs (M.roomFields) - and
-- heavy = true when the letter goes into the hands instead.
-- Item counts accompany, and never replace, the boolean delivery result.
-- `prepared` is an M.prepare result for this same letter made earlier in the same synchronous
-- handler (a purchase prepares before it debits): its objects are reused instead of built twice.
function M.claim(player, mailId, ...)
    local prepared = ...
    -- the account's box; the save that takes the letter is this login's (entry.claimLogin)
    local login = S.login(player)
    local username = S.accountOf(login)
    local o = owner(username, false)
    local entry = o and type(mailId) == "string" and o.entries[mailId] or nil
    if not entry then return { ok = false, error = "unknown_mail" } end
    if entry.state ~= "ready" and entry.state ~= "claiming" then return { ok = false, error = "already_claimed" } end
    -- a ledger file up to this letter's epoch could not be read: a claim of it the world lost may
    -- be in the part nobody read, so it is not handed over until that epoch leaves the history
    local gap = R.ledgerGap((EC.parseId(mailId)))
    if gap then
        anomaly(username, mailId, "claim-refused-ledger", { epoch = gap })
        return { ok = false, error = "ledger_unreadable", mailId = mailId }
    end
    local waiting = lostClaimPending(login, mailId)
    if waiting then
        anomaly(username, mailId, "claim-refused-lost", { login = waiting })
        return { ok = false, error = "lost_claim_pending", mailId = mailId }
    end
    local ms = EC.now()
    local total = #availableUnits(entry)
    if total < 1 then return { ok = false, error = "already_claimed" } end
    entry.qty = total
    entry.state = "claiming"
    local claimSeq = S.nextSeq()
    local res = deliver(player, entry, claimSeq, prepared)
    if res.ok then
        settle(o, entry, "claimed", ms)
        entry.claimLogin = login
        entry.claimSeq = claimSeq
        R.anchorClaim(entry, player, login)
        B.record(entry, res.items)
        if res.forced then anomaly(username, mailId, "delivery-kept-all", { qty = total }) end
        X.emit("mail.claimed", { mailId = mailId, username = username, item = entry.item, qty = entry.qty,
            price = entry.price, currency = entry.currency, txId = entry.txId, mailKind = entry.kind })
        local handedOver = tonumber(res.qty) or total
        return { ok = true, mailId = mailId, item = entry.item, qty = entry.qty,
            deliveredQty = handedOver, remainingQty = math.max(0, total - handedOver) }
    end
    if res.kept then
        local child = splitDelivered(player, o, entry, claimSeq, res.kept, ms)
        X.emit("mail.claimed", { mailId = child.id, username = username, item = child.item, qty = child.qty,
            price = child.price, currency = child.currency, txId = child.txId, mailKind = child.kind, partialOf = mailId })
        -- a claim the room cut short is an ordinary claim by count; only a failed take-back is an anomaly
        if not res.fitted then
            anomaly(username, mailId, "delivery-partial", { child = child.id, delivered = child.qty, remaining = entry.qty })
        end
        return M.roomFields({ ok = false, error = "delivery_partial", mailId = mailId, childMailId = child.id,
            item = entry.item, qty = total, deliveredQty = child.qty, remainingQty = entry.qty },
            player, res.unitWeight, (res.unitWeight or 0) * entry.qty, res.heavy)
    end
    entry.state = "ready"
    local out = { ok = false, error = res.error, mailId = mailId, item = entry.item, deliveredQty = 0, remainingQty = total }
    if res.error == "backpack_full" or res.error == "hands_full" then M.roomFields(out, player, res.unitWeight, res.unitWeight, res.heavy) end
    return out
end

-- The room numbers ride along with every copy of a claim result (reply, batch row, notice).
local ROOM_KEYS = { "unitWeight", "freeCapacity", "needWeight", "capacity", "heavy" }
local function copyRoom(out, claim)
    for _, k in ipairs(ROOM_KEYS) do out[k] = claim[k] end
    return out
end

-- Copy a claim result onto a reply or a notice. `delivered` stays the boolean it always was and
-- the item counts ride beside it, so nothing has to read a number out of a flag. claim = nil is
-- "no handover was attempted at all" (parked in the mailbox, winner not at a terminal).
function M.deliveryFields(out, claim, qty)
    if claim == nil then
        out.delivered, out.deliveredQty, out.remainingQty = false, 0, qty
        return out
    end
    out.delivered = claim.ok == true
    out.deliveryError = (not claim.ok) and claim.error or nil
    out.deliveredQty = claim.deliveredQty
    out.remainingQty = claim.remainingQty
    out.childMailId = claim.childMailId
    return copyRoom(out, claim)
end

-- One bounded synchronous chunk of the ids the client fixed when its batch started. Each letter
-- is an ordinary M.claim: whole when it fits, the whole units that fit when it does not (the rest
-- stays in the letter, delivery_partial with the room numbers), backpack_full when not one unit
-- fits - and in every case the next id is still tried. Only the ids that were never looked at
-- come back as `more`. At most
-- CLAIM_ALL_ENTRIES_MAX entries are looked at and CLAIM_ALL_ITEMS_MAX items are *prepared* per
-- call (a letter that failed spent its share of that budget all the same), and the first
-- claimable entry is always processed (ITEMS_MAX <= CLAIM_ALL_ITEMS_MAX), so a big letter can
-- never starve behind the budget. Failed ids are not among `more`, so resending the same id list
-- can only ever collect already_claimed and never swallows a letter that arrived since.
-- The id list is the whole state: no server-side job and no requestId cache.
-- Freeze policy is the single claim's: claiming is item movement, not money, and a frozen
-- account may still empty its mailbox (ECLedger gates the money side).
-- Returns { ok=true, results, more } or { ok=false, error }.
function M.claimAll(player, mailIds)
    if type(mailIds) ~= "table" then return { ok = false, error = "invalid_args" } end
    local n = #mailIds
    if n < 1 or n > M.CLAIM_ALL_IDS_MAX or EC.countKeys(mailIds) ~= n then return { ok = false, error = "invalid_args" } end
    local seen = {}
    for i = 1, n do
        local id = mailIds[i]
        if type(id) ~= "string" or id == "" or #id > 96 or seen[id] then return { ok = false, error = "invalid_args" } end
        seen[id] = true
    end
    local username = S.principal(player)
    local o = owner(username, false)
    local results, items, checks, more = {}, 0, 0, false
    for i = 1, n do
        local mailId = mailIds[i]
        if checks >= M.CLAIM_ALL_ENTRIES_MAX then more = true break end
        local entry = o and o.entries[mailId] or nil
        local ready = entry ~= nil and (entry.state == "ready" or entry.state == "claiming")
        local qty = entry and math.max(1, math.min(M.ITEMS_MAX, entry.qty or 1)) or 0
        if ready and items > 0 and items + qty > M.CLAIM_ALL_ITEMS_MAX then more = true break end
        checks = checks + 1
        if not entry then
            results[#results + 1] = { mailId = mailId, ok = false, error = "unknown_mail" }
        elseif not ready then
            results[#results + 1] = { mailId = mailId, ok = false, error = "already_claimed" }
        else
            items = items + qty
            local res = M.claim(player, mailId)
            results[#results + 1] = copyRoom({ mailId = mailId, ok = res.ok == true, error = (not res.ok) and res.error or nil,
                item = res.item, qty = res.qty, deliveredQty = res.deliveredQty, remainingQty = res.remainingQty,
                childMailId = res.childMailId }, res)
        end
    end
    return { ok = true, results = results, more = more }
end

-- ---------- list-out protocol (public API; contract recovery.publicApi) ----------

-- The three live list-outs (market listing, auction, system buyback) and every recovery path go
-- through these five calls; ECRecovery holds the state behind them. A live operation runs
-- beginOut -> remove the objects -> commit the listing / auction / mint -> finishOut, and
-- abortOut on any failure after the removal. Every refusal belongs to beginOut, before an object
-- or a coin has moved: a validation that fires after the commit is not a validation. A refusal
-- also carries a third return value - the detail of the one unit it was refused on (reason,
-- which item, which letter or operation, and the single next step) - which the callers put into
-- their reply as recoveryDetail. The first two return values are unchanged.
function M.beginOut(player, id, items, rec)
    return R.beginOut(player, id, items, rec)
end

function M.finishOut(username, id, rec, kind, ref)
    return R.finishOut(username, id, rec, kind, ref)
end

-- An abort after the removal (the fee or the payout was refused): the objects go back
-- (R.abortOut), and a heavy one back into both hands, as M.takeOut's own abort does.
function M.abortOut(player, id, items)
    local ok, err = R.abortOut(player, id, items)
    carryHeavy(player, type(items) == "table" and items or {})
    return ok, err
end

-- Hands holding any of the objects are emptied and the client told first (ISUnequipAction.lua:
-- 111-130: hands and sendEquip, then the container); an abort that puts the objects back puts
-- them back into those hands, so a heavy item is not left loose in the backpack.
function M.takeOut(player, id, items)
    local inv = player:getInventory()
    local held = releaseHands(player, items)
    local ok, err = pcall(function()
        for _, item in ipairs(items) do
            inv:Remove(item)
            if inv:contains(item) then error("item removal was not confirmed") end
            sendRemoveItemFromContainer(inv, item)
        end
    end)
    if ok then return true end
    EC.log("list-out removal failed: " .. tostring(err))
    local returned = R.abortOut(player, id, items)
    restoreHands(player, held)
    return false, returned and "delivery_failed" or "recovery_pending"
end

-- True once the world holds a committed transfer receipt for this operation - including one that
-- has since been sold, cancelled, expired or delisted. This is what stops an older player save
-- from resurrecting a finished operation, however many restarts happen in between.
function M.hasOut(id)
    return R.hasOut(id)
end

-- Read-only (admin lookup and the owner's own notice): records waiting for reconciliation.
function M.recoveryStatus(username)
    return R.status(username)
end

-- ---------- login reconciliation (rule three) ----------

local reconcileOuts   -- rows 4-6 (list-out), defined below

-- Evidence first, decisions second. One inventory walk, the account's transfer receipts and its
-- letters are all read before anything is changed: a reconcile that cleaned up as it went would
-- be judging a world it had just edited. Every branch below either converges on proof or leaves
-- the record exactly as it found it and counts it (R.hold) - nothing is guessed into existence
-- and nothing unproven is deleted.
--
local function reconcileMissingLetters(username, scan, blockedLetters, player)
    local changed = false
    for mailId, stamped in pairs(scan.stamped) do
        local stamp = stamped.stamp
        -- The letter is looked for wherever it is. A generation zero stamp never carried an
        -- owner and an object this pass adopted now carries the letter's, so asking only the
        -- holder can miss a letter that is plainly in the world - and its objects are then not
        -- rolled-back leftovers at all. An id two accounts hold is an ambiguity, and an
        -- ambiguity is never a licence to delete.
        local source = M.entryOf(stamp.owner or username, mailId)
        local why = nil
        if not source then source, why = M.findEntry(mailId) end
        if not source and why ~= "ambiguous" and not blockedLetters[mailId] then
            -- One letter id can be worn by objects from different claims of it: an old
            -- generation zero delivery whose branch was rolled back, and a current protocol 2
            -- delivery of the very same letter. The group's first stamp is not a verdict on all
            -- of them - judging the whole letter by it deletes the live objects because an old
            -- one happened to be scanned first. Each object is judged by the stamp it is
            -- actually wearing.
            --
            -- Generation zero objects are never removed here whatever their verdict says. Their
            -- letter is the one record that could still name them, the group record already says
            -- so, and removing one is an administrator's decision with a written reason - never
            -- a side effect of a login. Holding them per unit here would also stack one record
            -- per nail beside the group record that already covers them.
            local removed, dropped, unknownAlive = true, 0, false
            for _, row in ipairs(stamped.items) do
                local rowStamp = row.stamp
                local verdict = (rowStamp and rowStamp.durable == true) and "survived"
                    or R.verdict(rowStamp and rowStamp.epoch, tonumber(rowStamp and rowStamp.seq))
                if R.gen0Stamp(rowStamp) then
                    removed = false
                elseif verdict == "rolledback" then
                    local unit = rowStamp and rowStamp.unit or row.nativeId
                    local key = "unit:" .. mailId .. ":" .. tostring(unit)
                    local taken
                    if row.fullType == B.TYPE then
                        taken = B.reclaim(username, key, scan, row, player)
                    else
                        taken = R.removeUnit(username, key, row, { opId = mailId, unit = unit })
                    end
                    if taken then dropped = dropped + 1 else removed = false end
                else
                    removed = false
                end
            end
            -- The open question is the one beginOut refuses on and the reconciliation page vouches
            -- for (R.unverifiedClaimRows), so all three read it alike; removal above stays on the
            -- bounded history. "Could not ask" counts as alive here: an unreadable source is not
            -- proof that the letter behind this object is gone (report ER-10).
            for _, row in ipairs(R.unverifiedClaimRows(scan, mailId)) do
                if R.sourceAlive(row.stamp.srcRef) ~= false then unknownAlive = true; break end
            end
            if dropped > 0 then
                anomaly(username, mailId, "removed-rolled-back", { count = dropped, txId = stamp.txId })
                changed = true
                -- The stamp record only closes when the whole letter's objects are accounted
                -- for: one of them still standing here is one this login did not settle.
                if removed then
                    R.resolveHold(username, "stamp:" .. mailId, "removed")
                end
            end
            if unknownAlive then
                R.hold(username, "stamp:" .. mailId, "claim_epoch_unknown", { mailId = mailId, srcRef = stamp.srcRef })
            end
        end
    end
    return changed
end

-- A part row (R.scanUnits `fitted`) off the weapon it is on, the weapon staying; the owner's client
-- hears the weapon's new part list (syncHandWeaponFields, the packet ISRemoveWeaponUpgrade's server
-- side sends; SyncHandWeaponFieldsPacket.java:101,216-219).
local function takeOffPart(player, row, early)
    local host, part = row.host, row.item
    local ok = pcall(function() host:detachWeaponPart(part) end)
    for _, p in ipairs(S.Codec.fittedParts(host)) do
        if p == part then ok = false end
    end
    if not ok then return false end
    row.gone = true
    local function sync()
        pcall(syncHandWeaponFields, player, host)
        if #heldOf(player, { host }) > 0 then sendHands(player) end
    end
    if early then S.afterPlaced(player, sync) else sync() end
    return true
end

-- A world save newer than the player save leaves the older backpack holding objects the world
-- already moved out (listed, put up for auction or sold to the system). The copy carries no
-- stamp - the stamp is written at hand-over, after that player save - but it carries the type
-- and engine id a receipt recorded, and it may have changed hands since. In the hands of the
-- account that made the transfer, once that receipt is inside a world save the copy is taken
-- back, and every one is written down: an event line, a SYSTEM audit line that can mail it back
-- (R.noteReclaim keeps the snapshot), the holder's market history and a notice. What could make
-- a removal wrong is held instead: a
-- receipt this run has not seen saved (a rollback would take the operation away and leave
-- nothing), an id two objects of that type wear, an equipped or hotbar object, a bag with
-- contents. A heavy item in the hands is no equip slot (R.removalBlock): the hands are emptied
-- first, and put back if the removal does not happen.
-- `early` = the holder's first tick: what the client has to hear waits until it can be addressed.
-- A copy the server cannot tie to that transfer (R.sameCopy: another account made it) follows the
-- owner's option (R.copyPolicy): left alone as the ordinary item it is, held
-- (unit_spent_by_other), or taken back as well.
-- A transferred part can also stand fitted on another weapon of the older backpack (R.scanUnits
-- `fitted`): it is taken off that weapon the same way, and the weapon stays. One that came off a
-- taken-back copy (partsBack) is a loose object in the backpack by then and is judged as one.
local function reclaimStaleCopies(player, username, scan, early)
    local notices, noticeOf = {}, {}
    local inv = player:getInventory()
    local function later(fn) if early then S.afterPlaced(player, fn) else fn() end end
    local function judge(row, id, rows)
        local opId, receipt, proof = nil, nil, nil
        if not row.gone and row.stamp == nil then
            opId, receipt, proof = R.consumer({ src = "native", nativeId = id, item = row.fullType })
        end
        if opId and receipt and proof == "locator" and R.passesCopy(receipt, username, { nativeId = id }) then
            R.resolveHold(username, "unit:" .. opId .. ":" .. tostring(id), "released")
        elseif opId and receipt and proof == "locator" then
            local key, same = "unit:" .. opId .. ":" .. tostring(id), 0
            for _, other in ipairs(rows) do
                if not other.gone and other.fullType == row.fullType then same = same + 1 end
            end
            local blocked = (same > 1 and "duplicate_unit")
                or (R.receiptVerdict(receipt) ~= "survived" and "stale_copy_unsaved")
                or (R.sameCopy(receipt, username, nil, id) ~= true and R.copyPolicy() ~= R.COPY_TAKE and "unit_spent_by_other")
                or (row.host == nil and R.removalBlock(row, player))
            if not blocked then
                local removed, held, snapshot = false, nil, nil
                if row.host ~= nil then
                    snapshot = S.Codec.snapshot(row.item)
                    removed = takeOffPart(player, row, early)
                elseif partsBack(row.item, inv, receipt) then
                    snapshot = S.Codec.snapshot(row.item)
                    held = releaseHands(player, { row.item }, early)
                    removed = R.dropRow(row, early and player or nil)
                end
                if removed then
                    local foreign = receipt.owner ~= username and receipt.owner or nil
                    local reclaimId = R.noteReclaim({ username = username, owner = receipt.owner, opId = opId,
                        opKind = receipt.kind, item = row.fullType, unit = id, snapshot = snapshot })
                    R.resolveHold(username, key, "reclaimed")
                    X.emit("ledger.anomaly", { kind = "recovery", username = username, resolution = "stale-copy-reclaimed",
                        key = key, opId = opId, opKind = receipt.kind, owner = foreign, item = row.fullType, unit = id,
                        reclaimId = reclaimId })
                    X.audit({ action = "recovery", admin = "SYSTEM", target = username, field = opId, after = "reclaimed",
                        item = row.fullType, qty = 1, reclaimId = reclaimId, owner = foreign })
                    X.market(S.accountOf(username), { kind = "reclaimed", listingId = opId, item = row.fullType, qty = 1, other = foreign })
                    EC.log("recovery reclaimed stale " .. row.fullType .. " " .. tostring(id) .. " of " .. opId .. " from " .. username)
                    local notice = noticeOf[row.fullType]
                    if not notice then
                        notice = { item = row.fullType, qty = 0 }
                        noticeOf[row.fullType], notices[#notices + 1] = notice, notice
                    end
                    notice.qty = notice.qty + 1
                else
                    if held then restoreHands(player, held, early) end
                    blocked = "remove_unconfirmed"
                end
            end
            -- (the receipt this record stands on is kept while it is open, R.reclaimClosed)
            if blocked then
                R.holdUpdate(username, key, blocked, { opId = opId, unit = id, item = row.fullType, qty = 1 })
            end
        end
    end
    local taken = {}
    for id, rows in pairs(scan.byId) do
        for _, row in ipairs(rows) do
            judge(row, id, rows)
            if row.gone then taken[row.item] = true end
        end
    end
    for id, rows in pairs(scan.fitted or {}) do
        local all = {}
        for _, other in ipairs(scan.byId[id] or {}) do all[#all + 1] = other end
        for _, row in ipairs(rows) do all[#all + 1] = row end
        for _, row in ipairs(rows) do
            if taken[row.host] then
                -- went with its weapon, or came off it into the backpack (partsBack): judged loose there
                local still = false
                for _, p in ipairs(S.Codec.fittedParts(row.host)) do
                    if p == row.item then still = true end
                end
                row.gone = true
                if not still and inv:contains(row.item) then
                    judge({ item = row.item, container = inv, stamp = row.stamp, nativeId = id, fullType = row.fullType }, id, all)
                end
            else
                judge(row, id, all)
            end
        end
    end
    for _, notice in ipairs(notices) do later(function() S.reply(player, "recovery.reclaimed", notice) end) end
end

-- What a taken-back copy leaves behind: a SYSTEM audit line and an event, and for a copy the
-- server could not tie to the transfer (not `proven`, R.sameCopy) a snapshot an administrator can
-- mail back (R.noteReclaim; the account's own copy stands in its own listing or sale and needs none).
local function noteTaken(username, key, row, unit, opId, receipt, snapshot, proven)
    local owner = type(receipt) == "table" and receipt.owner or nil
    local foreign = owner ~= username and owner or nil
    local reclaimId = nil
    if not proven then
        reclaimId = R.noteReclaim({ username = username, owner = owner, opId = opId,
            opKind = type(receipt) == "table" and receipt.kind or nil, item = row.fullType, unit = unit, snapshot = snapshot })
    end
    X.emit("ledger.anomaly", { kind = "recovery", username = username, resolution = "stale-copy-reclaimed",
        key = key, opId = opId, owner = foreign, item = row.fullType, unit = unit, reclaimId = reclaimId })
    X.audit({ action = "recovery", admin = "SYSTEM", target = username, field = opId, after = "reclaimed",
        item = row.fullType, qty = 1, reclaimId = reclaimId, owner = foreign })
end

-- A delivered unit a transfer already moved out, still in this backpack: an old copy. The same
-- cautions as reclaimStaleCopies: an equipped or hotbar object is held (R.removalBlock), so is a
-- bag that still holds something (R.removeUnit), and the parts a listing left with the seller
-- come off first. `tally` counts what went, by type, for one notice a type (tellSpent).
local function takeSpent(player, username, key, row, token, opId, receipt, tally, early)
    local fields = { opId = opId, unit = token, item = row.fullType, qty = 1 }
    local blocked = R.removalBlock(row, player)
    if blocked then
        R.holdUpdate(username, key, blocked, fields)
        return false
    end
    local okParts, partsOff = pcall(partsBack, row.item, player:getInventory(), receipt)
    if not (okParts and partsOff) then
        R.holdUpdate(username, key, "remove_unconfirmed", fields)
        return false
    end
    local okShot, snapshot = pcall(S.Codec.snapshot, row.item)
    -- a copy not tied to the transfer goes only with the snapshot that can bring it back
    local proven = R.sameCopy(receipt, username, token, row.nativeId) == true
    if not okShot and not proven then
        R.holdUpdate(username, key, "legacy_item_unreadable", fields)
        return false
    end
    local held = releaseHands(player, { row.item }, early)
    if not R.removeUnit(username, key, row, fields, early and player or nil) then
        restoreHands(player, held, early)
        return false
    end
    noteTaken(username, key, row, token, opId, receipt, okShot and snapshot or nil, proven)
    tally[row.fullType] = (tally[row.fullType] or 0) + 1
    return true
end
local function tellSpent(player, tally, early)
    for item, qty in pairs(tally) do
        local notice = { item = item, qty = qty }
        if early then S.afterPlaced(player, function() S.reply(player, "recovery.reclaimed", notice) end)
        else S.reply(player, "recovery.reclaimed", notice) end
    end
end

-- The object a unit_spent_by_other record names, as this scan sees it: the stamped unit by its
-- token, an unstamped copy by its locator and type.
function M.heldUnit(scan, rec)
    local row = nil
    if type(rec.unit) == "string" then
        row = scan.byToken[rec.unit]
    else
        for _, candidate in ipairs(scan.byId[rec.unit] or {}) do
            if not candidate.gone and candidate.stamp == nil and candidate.fullType == rec.item then row = candidate; break end
        end
        for _, candidate in ipairs(row == nil and scan.fitted and scan.fitted[rec.unit] or {}) do
            if not candidate.gone and candidate.stamp == nil and candidate.fullType == rec.item then row = candidate; break end
        end
    end
    if row and not row.gone and not row.duplicate then return row end
    return nil
end

-- An administrator's decision on that record (ECAdmin, write-gated): the object is taken back
-- with its snapshot kept, exactly as the owner's option would have. A unit this mod delivered
-- goes the automatic way; any other object (unstamped, or named when it was first transferred)
-- is removed here, on that decision alone. Without a snapshot nothing is removed.
function M.reclaimHeld(player, username, rec, scan)
    local row = M.heldUnit(scan, rec)
    if row == nil then return false end
    local receipt, tally = R.receipt(rec.opId), {}
    local origin = R.originOf(row.item)
    if receipt == nil then
        -- past the pruned receipt, what the source letter kept of it (R.consumer), for that same transfer
        local opId, kept = R.consumer(origin)
        if opId ~= rec.opId or kept == nil then return false end
        receipt = kept
    end
    if row.host ~= nil then
        local okShot, snapshot = pcall(S.Codec.snapshot, row.item)
        if not okShot or not takeOffPart(player, row, nil) then return false end
        R.resolveHold(username, rec.key, "removed")
        noteTaken(username, rec.key, row, rec.unit, rec.opId, receipt, snapshot, nil)
        tally[row.fullType] = 1
    elseif origin ~= nil and origin.src == "mail" then
        if not takeSpent(player, username, rec.key, row, rec.unit, rec.opId, receipt, tally) then return false end
    else
        if R.removalBlock(row, player) then return false end
        local okParts, partsOff = pcall(partsBack, row.item, player:getInventory(), receipt)
        if not (okParts and partsOff) then return false end
        local okShot, snapshot = pcall(S.Codec.snapshot, row.item)
        if not okShot then return false end
        local held = releaseHands(player, { row.item })
        if not R.dropRow(row) then
            restoreHands(player, held)
            return false
        end
        R.resolveHold(username, rec.key, "removed")
        noteTaken(username, rec.key, row, rec.unit, rec.opId, receipt, snapshot)
        tally[row.fullType] = 1
    end
    tellSpent(player, tally)
    return true
end

-- First tick: the copies this account's own saved transfers moved out go at once, before the
-- client has sent anything. Everything that needs a judgement stays with the full pass.
local function reclaimSpent(player, username, scan)
    local tally = {}
    for token, row in pairs(scan.byToken) do
        if not row.gone and not row.duplicate then
            local opId, receipt, proof = R.consumer(R.originOf(row.item))
            if opId and proof == nil and R.sameCopy(receipt, username, token, row.nativeId) == true
                and R.receiptVerdict(receipt) == "survived" then
                takeSpent(player, username, "unit:" .. opId .. ":" .. token, row, token, opId, receipt, tally, true)
            end
        end
    end
    tellSpent(player, tally, true)
end

-- A letter claimed on proof (acceptClaimProof, settleLostClaims) delivered nothing new: the objects
-- in hand are its units, still stamped with the claim the world forgot. Left so, they read as a
-- rolled-back delivery once the claimed letter is pruned, and the login after that takes them back
-- (reconcileMissingLetters). While the proof still speaks for the letter - this login's, and no
-- delivery of it since - each of its units here that is not doubled, not transferred out and not
-- provable already moves onto the proof's claim point; token, letter and owner stay. A save that
-- loads without the moved stamp (the world kept the proof, the player save did not) is moved again
-- at its next login. A copy that came back from somewhere else after a real redelivery is never
-- moved: that delivery issued a new claim seq, and `proof.c` no longer matches.
local function anchorProven(player, login, entry, scan)
    local proof = entry.proof
    if type(proof) ~= "table" or counted(entry.state) or claimedBy(entry) ~= login
        or proof.c ~= (entry.claimSeq or false) then return 0 end
    local owed = {}
    for _, t in ipairs(availableUnits(entry)) do owed[t] = true end
    local letter, n = scan.stamped[entry.id], 0
    for _, row in ipairs(letter and letter.items or {}) do
        local stamp = row.stamp
        if not row.gone and not row.duplicate and type(stamp) == "table" and stamp.proto == R.PROTOCOL
            and type(stamp.unit) == "string" and owed[stamp.unit] and stamp.durable ~= true then
            local verdict = R.claimVerdict(stamp.epoch, tonumber(stamp.seq))
            local consumed, _, readable = R.consumer(R.originOf(row.item))
            if (verdict == "rolledback" or verdict == "unknown") and consumed == nil and readable ~= "unreadable" then
                stamp.epoch, stamp.seq = proof.e, proof.s
                S.syncItem(player, row.item)
                n = n + 1
            end
        end
    end
    if n > 0 then anomaly(login, entry.id, "proof-anchored", { qty = n }) end
    return n
end

-- The mail's existence proves its creation survived; its later claim need not have survived.
-- A stamp on an object this server walked in the backpack is what the save says of the letter
-- when the ledger has no claim of it (a line an earlier release still had queued, or a write that
-- failed), so the letter is marked claimed where it stands in the account's group (M.entryOf): a
-- letter a merge moved and a world rollback put back under the alias - with merging turned off
-- since - cannot be claimed a second time by the alias. The walk is over what the backpack holds,
-- never over a table the client wrote. What an object carries is not proof by itself (an object
-- changes hands): the letter is marked only when every unit it still owes stands here as an
-- object of the letter's own type (a stamp from before unit tokens stands for any one of them).
-- Anything less leaves the letter as it is.
-- a letter may name its item without the module; the engine's own lookup says which type that is
local function letterType(item)
    local ok, full = pcall(function()
        local script = ScriptManager.instance:FindItem(item)
        return script and script:getFullName() or nil
    end)
    return ok and type(full) == "string" and full or item
end
local function provesWhole(entry, letter)
    local seen, loose, wanted = {}, 0, letterType(entry.item)
    for _, row in ipairs(letter.items) do
        local unit = row.stamp and row.stamp.unit
        if not row.gone and not row.duplicate and row.fullType == wanted then
            if type(unit) == "string" then seen[unit] = true else loose = loose + 1 end
        end
    end
    local owed = availableUnits(entry)
    for _, token in ipairs(owed) do
        if not seen[token] then loose = loose - 1 end
    end
    return #owed > 0 and loose >= 0
end

local function proveClaims(player, login, account, scan, blockedLetters, ms)
    local changed = false
    for mailId, letter in pairs(scan.stamped) do
        local entry = not blockedLetters[mailId] and M.entryOf(account, mailId) or nil
        if entry and counted(entry.state) and provesWhole(entry, letter) and acceptClaimProof(entry, ms, login, player) then
            anomaly(login, mailId, "mark-claimed", entry.owner ~= account and { owner = entry.owner } or nil)
            changed = true
        end
        if entry and anchorProven(player, login, entry, scan) > 0 then changed = true end
    end
    return changed
end

-- One event per letter per session where a redelivery is refused for want of an anchor that
-- could prove the save older (tie, or a letter claimed before anchors existed). "contained" -
-- the save has the claim and the item was used - is the ordinary case and says nothing.
local function noteRefused(session, login, mailId, order)
    if order == "contained" or session.noted[mailId] then return end
    session.noted[mailId] = true
    anomaly(login, mailId, "redelivery-refused", { reason = order })
end

-- A claimed letter the server will not hand over again by itself: it stays claimed, nothing is
-- delivered and no life is raised, and one event per letter per process says why, with the item
-- and the quantity, so an administrator reading the events can make it good by hand if the player
-- reports it. No hold and no button: the letter goes with the claimed TTL like any other.
local refusedOnce = {}
local function refuseRedelivery(login, entry, reason, extra)
    local key = login .. "|" .. entry.id
    if refusedOnce[key] then return end
    refusedOnce[key] = true
    local fields = { reason = reason, item = entry.item, qty = #availableUnits(entry) }
    for k, v in pairs(extra or {}) do fields[k] = v end
    anomaly(login, entry.id, "redelivery-refused", fields)
end

-- The one entry of every automatic delivery of an already-claimed letter. A ledger file up to the
-- letter's epoch that could not be read in full may hide the life that took it (the death line of
-- R.newLife): hours cannot tell that character from this one, so the letter stays claimed - the
-- same gap M.claim refuses on.
local function redeliverOne(player, login, box, entry, ms)
    local avail = availableUnits(entry)
    if #avail == 0 then return false end
    local gap = R.ledgerGap((EC.parseId(entry.id)))
    if gap then
        refuseRedelivery(login, entry, "ledger_unreadable", { epoch = gap })
        return false
    end
    local claimSeq = S.nextSeq()
    local proxy = { id = entry.id, owner = entry.owner, kind = entry.kind, item = entry.item,
        qty = #avail, units = avail, txId = entry.txId, snapshot = entry.snapshot,
        listingId = entry.listingId, parentMailId = entry.parentMailId }
    local result = deliver(player, proxy, claimSeq)
    if result.ok then
        entry.claimSeq, entry.claimedAt, entry.claimLogin = claimSeq, ms, login
        -- anchored to this session: wiping or replaying anything can never get it a second time
        R.anchorClaim(entry, player, login)
        B.record(entry, result.items)
        anomaly(login, entry.id, "redelivered", { qty = result.qty })
    elseif result.kept then
        local child = splitDelivered(player, box, entry, claimSeq, result.kept, ms)
        anomaly(login, entry.id, "redeliver-partial", { child = child.id, delivered = child.qty, remaining = entry.qty })
    else
        reopen(box, entry)
        anomaly(login, entry.id, "requeued", { reason = result.error })
    end
    return true
end

-- A claimed letter this login took, with no stamped object of it in this backpack, is handed over
-- again only when its anchor proves this save was written before the claim (R.claimOrder
-- "predates"). A letter claimed by an older life of this login is settled: a life only ever ends
-- with a death the server saw (M.onDeath, or its ledger line harvested after a rollback).
-- A lifeBreak (M.onNewGame) proves nothing by itself: a character was created while this letter
-- was claimed, but a split-screen seat fires the same event under this login, and a reconnect
-- makes a new object and session for the same character (ServerPlayerDB.java:255-259,
-- GameServer.java:2814). So a save that predates a marked claim is neither a new life nor owed
-- the letter: it stays claimed and the refusal is written once (refuseRedelivery).
local function redeliverMissing(player, login, account, scan, blockedLetters, ms)
    local session, lifeNow, changed = R.session(player), R.life(login), false
    local todo = {}
    for _, box in ipairs(groupBoxes(account)) do
        for mailId, entry in pairs(box.entries) do
            if entry.state == "claimed" and claimedBy(entry) == login and not scan.stamped[mailId]
                and not blockedLetters[mailId] then
                todo[#todo + 1] = { box = box, entry = entry }
            end
        end
    end
    for _, item in ipairs(todo) do
        local entry = item.entry
        local order = R.claimOrder(entry, player)
        local brk = entry.lifeBreak
        if tonumber(entry.claimLife) ~= nil and tonumber(entry.claimLife) < lifeNow then
            entry.state, entry.lifeBreak = "settled", nil
            anomaly(login, entry.id, "settled-old-life")
            changed = true
        elseif order == "predates" and brk ~= nil then
            refuseRedelivery(login, entry, "lifebreak_unproven")
        elseif order == "predates" then
            changed = redeliverOne(player, login, item.box, entry, ms) or changed
        else
            -- a later object of this login holding the claim is the same character: the mark is
            -- spent. The object online when it was made proves nothing.
            if order == "contained" and (brk == true or (type(brk) == "string" and brk ~= session.sid)) then
                entry.lifeBreak = nil
            end
            noteRefused(session, login, entry.id, order)
        end
    end
    return changed
end

-- ---------- claims the world lost (rollback ledger, harvested at start) ----------

-- The letter the lost claims of `rec` are about, if the world still owes it: the whole letter
-- still counted, or - for a split child the rollback took - its parent, still holding every
-- token of it.
local function lostTarget(rec, mailId)
    local holder = rec.o or S.accountOf(rec.l)
    local entry = M.entryOf(holder, mailId)
    if entry then return counted(entry.state) and entry or nil, nil end
    if type(rec.p) ~= "string" or type(rec.u) ~= "table" or #rec.u == 0 then return nil, nil end
    local parent = M.entryOf(holder, rec.p)
    if not parent or not counted(parent.state) then return nil, nil end
    local avail = {}
    for _, t in ipairs(availableUnits(parent)) do avail[t] = true end
    for _, t in ipairs(rec.u) do
        if not avail[t] then return nil, nil end
    end
    return nil, parent
end

-- The child the rollback took, back under its own id with its exact tokens (the stamps in the
-- save name it), cut out of the parent exactly as splitDelivered did.
local function carveChild(parent, mailId, rec, login, ms)
    local child = M.add(parent.owner, { kind = parent.kind, item = parent.item, qty = #rec.u,
        txId = parent.txId, price = parent.price, currency = parent.currency, seller = parent.seller,
        snapshot = parent.snapshot, listingId = parent.listingId, parentMailId = parent.id, units = rec.u }, mailId)
    if not child then return nil end
    local take, left = {}, {}
    for _, t in ipairs(rec.u) do take[t] = true end
    for _, t in ipairs(letterUnits(parent)) do
        if not take[t] then left[#left + 1] = t end
    end
    parent.units, parent.qty = left, #left
    parent.qty = #availableUnits(parent)
    if parent.qty == 0 then
        settle(md.mailbox.byOwner[parent.owner], parent, "claimed", ms)
        parent.claimLogin = login
    end
    return child
end

-- Every lost claim of one letter, judged against the save that just loaded. One the save holds -
-- the same life, no start at or after it that loaded a save below its hours (this session's own
-- start included), or a fork nobody can rule out any more (trimmed starts) - makes the letter
-- claimed under that claim; a claim of an older life went with that character (settled); only
-- when every claim is one the save never had does the letter stay ready. A letter with more lost
-- claims than LOST_PER_LETTER is claimed outright: nothing past the bound was kept to judge.
-- Returns state ("claimed" | "settled" | nil), the claim to anchor on, and why.
M.LOST_PER_LETTER = 8
local function judgeLost(login, rec, lifeNow)
    if rec.over then return "claimed", nil, "lost-claims-overflow" end
    local best, old, why = nil, nil, nil
    for _, c in pairs(rec.claims) do
        local life = tonumber(c.life) or 0
        if not c.excluded then
            if life < lifeNow then old = c
            elseif life > lifeNow then c.excluded = true
            else
                local fork = R.forkedAfter(login, life, c.e, c.s, c.h, false)
                if fork == true then c.excluded = true
                else
                    if best == nil or R.later(c.e, c.s, best.e, best.s) then best = c end
                    if fork == "unknown" then why = "lost-claim-fork-unknown" end
                end
            end
        end
    end
    if best then return "claimed", best, why end
    if old then return "settled", old, nil end
    return nil
end

-- The latest rolled-back lifeBreak mark of each login, from this start's harvest (R.noteMark):
-- a character was made, or died unverified, after the claims before it.
local harvestedMarks = {}

-- At this login's first sighting, right after its own start line: the claims the world lost for
-- it are settled against the save that just loaded (judgeLost). The records stay, judged again
-- by a later start, until their epoch leaves the history (harvestLedger).
-- A lost claim older than a harvested mark of this login is never judged "the save never had
-- it": the save that loaded may be the character made after it, whose hours say nothing about
-- the claim. Such a letter is claimed and marked, so it is refused to a save that predates the
-- claim and a save that holds it spends the mark.
local function settleLostClaims(login, ms)
    local lost = R.lostClaims(login, false)
    if lost == nil then return end
    local lifeNow, mark = R.life(login), harvestedMarks[login]
    for mailId, rec in pairs(lost) do
        local entry, parent = lostTarget(rec, mailId)
        if entry ~= nil or parent ~= nil then
            local state, c, why = judgeLost(login, rec, lifeNow)
            local marked = nil
            if mark ~= nil and state ~= "settled" then
                for _, cc in pairs(rec.claims) do
                    if R.later(mark.e, mark.s, cc.e, cc.s) and (marked == nil or R.later(cc.e, cc.s, marked.e, marked.s)) then
                        marked = cc
                    end
                end
                if marked ~= nil and state == nil then state, c, why = "claimed", marked, "lost-claim-marked" end
            end
            if state ~= nil then
                entry = entry or carveChild(parent, mailId, rec, login, ms)
                local box = entry and md.mailbox.byOwner[entry.owner] or nil
                if box then
                    settle(box, entry, state, ms)
                    -- this login's own save has decided the letter: other logins of the account
                    -- no longer wait on it (lostClaimPending)
                    rec.judged = true
                    entry.claimLogin, entry.claimSess, entry.lifeBreak = login, nil, marked ~= nil or nil
                    if marked ~= nil then entry.brkE, entry.brkS = mark.e, mark.s end
                    if c then
                        entry.claimSeq, entry.claimEpoch, entry.claimHours, entry.claimLife = c.s, c.e, c.h, tonumber(c.life) or 0
                    end
                    -- the objects this save holds keep the lost claim's stamp (anchorProven)
                    if state == "claimed" then noteProof(entry) end
                    anomaly(login, mailId, state == "claimed" and "mark-claimed-ledger" or "settled-old-life",
                        why and { reason = why } or nil)
                end
            end
        end
    end
end

-- ---------- a character's end (rule five, part one) ----------

-- The claimed letters of one login, wherever they stand in its account group: another login of
-- the same account keeps its own.
local function claimedLetters(login)
    local out = {}
    for _, box in ipairs(groupBoxes(S.accountOf(login))) do
        for _, entry in pairs(box.entries) do
            if entry.state == "claimed" and claimedBy(entry) == login then out[#out + 1] = entry end
        end
    end
    return out
end

-- The claimed letters of `login` are marked (lifeBreak, M.onNewGame): a later save that predates
-- a marked claim is refused its redelivery, and any later save that contains it spends the mark.
-- The mark goes to the rollback ledger as well (R.noteMark): a world rollback to before it but
-- after the claims would otherwise forget it (harvestLedger puts it back). A client can repeat
-- CreatePlayer without dying (LuaManager.java:6617-6635 -> CreatePlayerPacket), and the ledger is
-- read in full at every start, so a line is written only when this call marks a letter no mark
-- covered yet. Two different marks on one letter become `true` (every later session refused).
local function markLetters(login, mark, why)
    local marked, fresh = claimedLetters(login), 0
    for _, entry in ipairs(marked) do
        if entry.lifeBreak == nil then
            entry.lifeBreak, fresh = mark, fresh + 1
        elseif entry.lifeBreak ~= mark then
            entry.lifeBreak = true
        end
    end
    if fresh > 0 then
        R.noteMark(login)
        X.emit("mailbox.lifeBreak", { username = login, count = fresh, unverified = why == "unverified" or nil })
    end
    return #marked
end

-- A death of `login`'s character: the letters that very login claimed went with it (settled),
-- and the next character is a new life - a world rollback to before this death still settles
-- them (the ledger's life line outlives the world save). `how`: nil for the verified seat whose
-- OnCharacterDeath ran, "unseen" for a verified object whose event never came. `session` is the
-- object that died (ECRecovery notes the death only when it was the login's newest object).
local function settleDeath(login, how, session)
    local settled = claimedLetters(login)
    for _, entry in ipairs(settled) do entry.state, entry.lifeBreak = "settled", nil end
    if #settled > 0 then
        X.emit("mailbox.settled", { username = login, count = #settled, unseen = how == "unseen" or nil })
    end
    if how ~= nil then
        EC.log("mailbox death of " .. login .. " (" .. how .. "): " .. tostring(#settled) .. " claimed letter(s) settled")
    end
    R.newLife(login, session)
end

-- The death of a seat the binding does not vouch for, under the seat's own name (Id.seatName).
-- An existing account can be entered from any Steam account that knows its password
-- (ServerWorldDatabase.authClient :1026-1135, LoginPacket.java:208-209), so such a death must not
-- leave its claims redeliverable; but the name is no proof - a client that delays ConnectCoop
-- past the rename windows can sit under a victim's name unflagged - so nothing is settled and no
-- life starts. The claimed letters are only marked: the character that comes back predates its
-- claims and is refused them, and a save of the victim that holds its claims spends the mark.
local function markUnverifiedDeath(login, how)
    local n = markLetters(login, true, "unverified")
    EC.log("mailbox death of " .. login .. " (unverified" .. (how and (", " .. how) or "") .. "): "
        .. tostring(n) .. " claimed letter(s) marked, none settled")
end

-- A dead object whose death M.onDeath never processed, found at the first sighting of the
-- login's next object or when the prune drops it: handled like a death, once - settled for a
-- verified object, marked for one never verified.
local function settleUnseenDeath(_, login, session, unverified)
    if session.died then return end
    session.died = true
    if unverified then markUnverifiedDeath(login, "unseen") else settleDeath(login, "unseen", session) end
end

-- Once per session, the first tick its login is verified (or the first command, whichever
-- comes first): the session start goes into the ledger, the claims the world lost are settled,
-- and the stamps in the backpack exactly as the save loaded them - before the client has had a
-- chance to move anything - mark their letters claimed. The old copies this account's own saved
-- transfers moved out are taken back here as well, announced once the client can be addressed.
-- Nothing is handed over here, so a client that is not ready yet misses nothing.
function M.firstSight(player, login, session)
    if session.proved or type(login) ~= "string" then return end
    session.proved, session.login = true, login
    -- a dead object of this login the death event never reached is its last character: handled
    -- before this one's start line, lost claims and redelivery are judged
    for _, d in ipairs(R.unsettledDeaths(login, player)) do
        settleUnseenDeath(d.player, login, R.session(d.player), d.unverified)
    end
    local ms = EC.now()
    R.noteStart(login, session)
    -- a save whose hours cannot be read proves nothing either way: its lost claims wait
    if session.h0 ~= nil then settleLostClaims(login, ms) end
    local inv = player:getInventory()
    local scan = inv and R.scanUnits(inv) or nil
    if scan == nil or scan.failed then return end
    -- neither removal may keep the proofs below from being read (session.proved is set already)
    local okStale, staleErr = pcall(reclaimStaleCopies, player, login, scan, true)
    local okSpent, spentErr = pcall(reclaimSpent, player, login, scan)
    if not (okStale and okSpent) then
        EC.log("mailbox first-tick reclaim failed for " .. login .. ": " .. tostring(staleErr or spentErr))
    end
    -- the letters a live commitment of this save consumed are left to the full pass
    local blocked = {}
    for _, receipt in ipairs(R.ownerReceipts(login)) do
        if R.receiptVerdict(receipt) == "current" then
            for _, unit in ipairs(receipt.units or {}) do
                if unit.m then blocked[unit.m] = true end
            end
        end
    end
    proveClaims(player, login, S.accountOf(login), scan, blocked, ms)
end

-- Before the first economy command of a session (S.dispatch): one full reconcile, so no command
-- can act on a letter the save's evidence has not been matched against yet. A pass that failed
-- is tried again, at most every RECONCILE_RETRY_MS.
M.RECONCILE_RETRY_MS = 5000
function M.ensureReconciled(player)
    if not md or S.login(player) == nil then return end
    local session = R.session(player)
    if session.reconciled then return end
    local now = EC.now()
    if session.reconcileAt ~= nil and now - session.reconcileAt < M.RECONCILE_RETRY_MS then return end
    session.reconcileAt = now
    local ok, err = pcall(M.reconcile, player)
    if not ok then EC.log("mailbox reconcile before a command failed for " .. S.claimedName(player) .. ": " .. tostring(err)) end
end
S.ensureReconciled = M.ensureReconciled

-- Rule five: the dead character's modData is gone with the corpse, but its pendingOuts are
-- still needed to rebuild listings after a rollback; keep them in memory until the next
-- character exists (OnNewGame) and write them into that one (spec 19.7 rule five, part two).
-- While they wait here no pass closes their receipts (M.reconcile).
local carryOver = {}

-- Returns true when the whole pass ran, or false plus "read_failed" when it could not read what
-- it had to judge (no inventory, or a walk that threw halfway). A caller that only checks pcall
-- would otherwise read "the backpack is unreadable, the account is held" as a completed
-- reconciliation and report it as a successful recheck.
function M.reconcile(player)
    -- Recovery is judged per save: holds, receipts and pending outs are this login's. The letters
    -- are the account's, and only the ones this login claimed can be redelivered to it.
    local username = S.login(player)
    local account = S.accountOf(username)
    local session = R.session(player)
    -- an old row refused its return (ECRecovery judgeReturn) is no save of anything to judge
    if session.phantom then return true end
    if not session.proved then M.firstSight(player, username, session) end
    local inv = player:getInventory()
    if not inv then
        R.hold(username, "inventory", "inventory_unreadable", {})
        S.reply(player, "recovery.status", R.status(username))
        return false, "read_failed"
    end
    local p, ms = R.playerData(player), EC.now()
    local scan = R.scanUnits(inv)
    if scan.failed then
        R.hold(username, "inventory", "inventory_unreadable", {})
        S.reply(player, "recovery.status", R.status(username))
        return false, "read_failed"
    end
    R.resolveHold(username, "inventory", "readable")
    for token in pairs(scan.duplicates) do
        R.hold(username, "duplicate:" .. token, "duplicate_unit", { unit = token })
    end
    if scan.malformed > 0 then anomaly(username, "-", "stamp-malformed", { qty = scan.malformed }) end
    local o = owner(username, false)
    local receipts, changed = R.ownerReceipts(username), false
    local protected, blockedLetters = {}, {}
    -- An older player may have no pending at all. Insure current commitments before changing that save.
    -- A discard is no commitment: nothing was handed out, and its decision lives in the journal
    -- (R.discardPending), so there is nothing to insure - and its empty record is no pending.
    for _, receipt in ipairs(receipts) do
        if R.transferVerdict(receipt) == "current" and not p.pendingOuts[receipt.id] and receipt.kind ~= "discard" then
            if type(receipt.replay) == "table" and EC.countKeys(p.pendingOuts) < R.PENDING_MAX then
                p.pendingOuts[receipt.id] = R.copyReplay(receipt.replay)
                changed = true
            else
                protected[receipt.id] = true
                R.hold(username, "receipt:" .. receipt.id, "replay_unavailable", { opId = receipt.id })
                for _, unit in ipairs(receipt.units or {}) do
                    if unit.m then blockedLetters[unit.m] = true end
                end
            end
        end
    end
    if changed then R.transmit(player) end
    -- Reattach rolled-back split units before a later parent proof settles its remainder.
    local remapped = false
    for mailId, stamped in pairs(scan.stamped) do
        local stamp = stamped.stamp
        local parent = stamp.parentMailId and M.entryOf(stamp.owner or username, stamp.parentMailId)
        if not M.entryOf(stamp.owner or username, mailId) and parent then
            local available, kept = {}, {}
            for _, token in ipairs(availableUnits(parent)) do available[token] = true end
            for _, row in ipairs(stamped.items) do
                local token = row.stamp and row.stamp.unit
                if token and available[token] and not scan.duplicates[token] then kept[#kept + 1] = row.item end
            end
            if #kept > 0 and S.sameAccount(parent.owner, username) then
                local claimSeq = S.nextSeq()
                if counted(parent.state) then
                    splitDelivered(player, o, parent, claimSeq, kept, ms, true)
                else
                    for _, item in ipairs(kept) do
                        local token = R.stampOf(item).unit
                        item:getModData()[EC.PLAYER_MODDATA_KEY] = stampFor(parent, claimSeq, token)
                        S.syncItem(player, item)
                    end
                end
                -- the rebuilt child carries the same stamps, so the proofs below see it as claimed
                anomaly(username, mailId, "child-reattached", { parent = parent.id, qty = #kept })
                remapped, changed = true, true
            elseif #kept > 0 then
                blockedLetters[mailId] = true
                R.hold(username, "stamp:" .. mailId, "foreign_split_owner", { mailId = mailId, owner = parent.owner })
            end
        end
    end
    if remapped then
        R.transmit(player)
        scan = R.scanUnits(inv)
        if scan.failed then
            R.hold(username, "inventory", "inventory_unreadable", {})
            S.reply(player, "recovery.status", R.status(username))
            return false, "read_failed"
        end
    end
    -- Keep a proven verdict with its unit before the epoch archive forgets it too (R.claimVerdict).
    for _, row in pairs(scan.byToken) do
        local stamp = row.stamp
        if stamp and stamp.proto == R.PROTOCOL and stamp.durable ~= true
            and R.claimVerdict(stamp.epoch, tonumber(stamp.seq)) == "survived" then
            stamp.durable = true
            S.syncItem(player, row.item)
        end
    end
    changed = proveClaims(player, username, account, scan, blockedLetters, ms) or changed
    -- before the pending judgement: a copy still standing on a receipt's locator reads there as
    -- an ambiguous original and would hold a record this pass is about to settle
    reclaimStaleCopies(player, username, scan)
    local outChanged, handled = reconcileOuts(player, p, scan, username)
    changed = outChanged or changed
    -- Generation zero (report #2 / #4). Delivery stamps written before unit tokens existed, and
    -- the protocol 2 tokens this server adopted them under. Both are cold paths over the letters
    -- this one scan already grouped: one source lookup per letter, never one per object.
    --   adopt  - the letter is there, claimed under this very claim seq, with an unissued slot:
    --            the object is named for good and the refusal an administrator was looking at is
    --            resolved against an observation.
    --   rebind - the world went back below an adoption while the object kept its token: the same
    --            token goes into the letter again - never recomputed from the rebuilt object's
    --            new engine id - together with the consumption a surviving receipt recorded, so
    --            availableUnits still subtracts what was transferred out.
    --   hold   - one record per letter carrying its ids and the reason. A source that is gone has
    --            no quantity and no owner to infer, and this server does not invent either.
    local legacyCtx = { letters = {}, scan = scan }
    for mailId, stamped in pairs(scan.stamped) do
        local named, failure, rebound = {}, nil, 0
        for _, row in ipairs(stamped.items) do
            -- An object this pass already removed is not a source of anything.
            local stamp = (not row.gone) and row.stamp or nil
            if R.gen0Stamp(stamp) then
                local origin = R.originOf(row.item)
                if origin and origin.gen0 then
                    local bound, info = R.adoptGen0(player, row.item, origin, legacyCtx)
                    if bound then
                        named[#named + 1] = bound.unit
                        row.stamp = R.stampOf(row.item)
                        -- Two objects naming one token is a duplicate, not a replacement. The
                        -- group check refuses a letter whose objects share an engine id before
                        -- anything is written, so this only ever guards the snapshot itself.
                        local worn = scan.byToken[bound.unit]
                        if worn ~= nil and worn ~= row then
                            worn.duplicate, row.duplicate = true, true
                            scan.duplicates[bound.unit] = true
                        else
                            scan.byToken[bound.unit] = row
                        end
                    else
                        failure = info
                    end
                end
            elseif type(stamp) == "table" and R.gen0Unit(stamp.unit) then
                -- A world rollback below an adoption left the object wearing its token while the
                -- letter stopped listing it. Putting it back is the same decision as making it in
                -- the first place and goes through the same proof: the letter must still be that
                -- generation zero letter, claimed under this very claim seq, with a slot that was
                -- never issued to anyone else. A matching prefix proves none of that.
                local entry = M.entryOf(stamp.owner or username, mailId)
                if entry and S.sameAccount(entry.owner, username)
                    and R.gen0Admit(entry, stamp.unit, stamp.seq, scan, true) == "bound" then
                    rebound = rebound + 1
                end
            end
        end
        if #named > 0 then
            stamped.stamp = stamped.items[1].stamp
            R.resolveHold(username, "legacy:" .. mailId, "bound")
            R.resolveHold(username, "stamp:" .. mailId, "bound")
            anomaly(username, mailId, "legacy-bound", { qty = #named, units = table.concat(named, ",") })
            changed = true
        end
        if rebound > 0 then
            anomaly(username, mailId, "legacy-rebound", { qty = rebound })
            changed = true
        end
        if failure then R.holdGen0(username, failure) end
    end
    o = owner(username, false)
    local consumed = {}
    for token, row in pairs(scan.byToken) do
        local origin = R.originOf(row.item)
        local opId, receipt, proof = R.consumer(origin)
        local sourceKey = "unit:source:" .. token
        if proof == "unreadable" then
            if origin and origin.mailId then blockedLetters[origin.mailId] = true end
            R.hold(username, sourceKey, "source_state_unknown",
                { unit = token, item = row.fullType, mailId = origin and origin.mailId })
        else
            local held = R.heldRecord(username, sourceKey)
            if held and held.reason == "source_state_unknown" then
                R.resolveHold(username, sourceKey, "source_readable")
            end
        end
        if opId and proof == "locator" then
            if origin.mailId then
                blockedLetters[origin.mailId] = true
                R.holdGen0(username, { mailId = origin.mailId, reason = "legacy_unit_consumed",
                    opId = opId, item = row.fullType, epoch = origin.epoch, seq = origin.seq })
            else
                R.hold(username, "unit:" .. opId .. ":" .. tostring(row.nativeId), "stale_native_copy",
                    { opId = opId, unit = row.nativeId, item = row.fullType, qty = 1 })
            end
        elseif opId then
            local durable = R.receiptVerdict(receipt) == "survived"
            local insured = receipt and receipt.owner == username and p.pendingOuts[opId] ~= nil and not protected[opId]
            consumed[token] = { opId = opId, proof = durable or insured, origin = origin, receipt = receipt }
            if not durable and not insured and origin and origin.mailId then blockedLetters[origin.mailId] = true end
        end
    end
    changed = redeliverMissing(player, username, account, scan, blockedLetters, ms) or changed
    changed = reconcileMissingLetters(username, scan, blockedLetters, player) or changed
    local spent = {}
    for token, info in pairs(consumed) do
        local row = scan.byToken[token]
        if row and not row.gone then
            local key = "unit:" .. info.opId .. ":" .. token
            local same = R.sameCopy(info.receipt, username, token, row.nativeId)
            if R.passesCopy(info.receipt, username, info.origin) then
                if R.releaseCopy(player, username, row.item, token, info.opId, info.receipt) then changed = true end
            elseif same ~= true and not (info.proof and R.copyPolicy() == R.COPY_TAKE) then
                -- (the receipt this record stands on is kept while it is open, R.reclaimClosed)
                R.holdUpdate(username, key, "unit_spent_by_other", { opId = info.opId, unit = token, item = row.fullType, qty = 1 })
            elseif info.proof then
                if takeSpent(player, username, key, row, token, info.opId, info.receipt, spent) then changed = true end
            else
                R.hold(username, key, "current_commitment_uninsured", { opId = info.opId, unit = token })
            end
        end
    end
    tellSpent(player, spent)
    R.resolveObserved(username, p, scan)
    for _, receipt in ipairs(receipts) do
        -- The source is asked on every pass, whether or not the save still carries the pending
        -- record. Skipping the question while the record is insured is what made this evidence
        -- unreachable in the ordinary same-epoch case: an operator would never learn that the
        -- working set stopped shrinking because a lookup could not run (report ER-10).
        local key = "receipt:" .. receipt.id
        -- A return's ref is the letter; sourceAlive looks up the operation to find that letter.
        local returning = receipt.kind == "return"
        local alive = R.sourceAlive(returning and receipt.id or receipt.ref)
        if alive == nil then
            -- held with its own opId, which also keeps the receipt from being retired by any
            -- other path while this account has an open question about it
            R.hold(username, key, "source_state_unknown", { opId = receipt.id, kind = receipt.kind })
        elseif alive == false or returning then
            -- A readable return clears the lookup failure even while the letter waits.
            -- Do not clear a replay failure that happens to share this key.
            local held = R.heldRecord(username, key)
            if held and not held.resolvedAt and held.reason == "source_state_unknown" then
                R.resolveHold(username, key, "source_readable")
            end
        end
        -- Retiring is a separate decision from reading: a save that still carries the pending
        -- record reopens the receipt (rule three), and only a receipt whose source this server
        -- established is gone, with no open question left on it, is filed.
        -- Older saves may have closed a waiting return. Keep it open even if the lookup failed.
        if p.pendingOuts[receipt.id] or (returning and alive ~= false) then
            R.reopenReceipt(username, receipt)
        elseif alive == false and not R.unresolvedOp(username, receipt.id)
            and not (carryOver[username] and carryOver[username][receipt.id]) then
            R.closeReceipt(username, receipt, ms)
        end
    end
    if changed then R.transmit(player) end
    S.reply(player, "recovery.status", R.status(username))
    session.reconciled = true
    return true
end

-- A pending the loaded save provably never had (pending_not_in_save with verdict.autoDiscard: the
-- save loaded below the transfer's commit in the same life, or a recorded start of that life
-- did) is in practice a replayed or forged record, and it could never be rebuilt - the
-- administrator's only choice was discard. That discard is done here by the same function
-- (R.discardPending: a journal discard line, a void receipt, nothing refunded), the pending is
-- dropped and no record is opened, so it never counts against the account's held limit. SYSTEM
-- audit line and one anomaly name what it was. A tie within the tick band or a fork only the
-- trimmed-start floor allows is no proof: those stay a hold for the administrator.
local function autoDiscard(player, username, id, pend, verdict)
    local proof = type(verdict.replay) == "table" and verdict.replay or nil
    local ok, err = R.discardPending(username, player, id, pend, proof, tonumber(verdict.serverSeq))
    if not ok then
        EC.log("mailbox auto-discard of " .. id .. " for " .. username .. " refused: " .. tostring(err))
        return false
    end
    local src = proof or pend
    local snapshot = type(src.snapshot) == "table" and src.snapshot or nil
    local item = verdict.item or (snapshot and snapshot.type) or nil
    local qty = tonumber(src.qty)
    R.resolveHold(username, "pend:" .. id, "auto_discard")
    X.emit("ledger.anomaly", { kind = "mailbox", username = username, opId = id, resolution = "pending-auto-discarded",
        reason = verdict.saveOrder, proof = verdict.saveProof, item = item, qty = qty, opKind = src.kind })
    X.audit({ action = "recovery", admin = "SYSTEM", target = username, field = id, before = "pending_not_in_save",
        after = "discard", item = item, qty = qty })
    EC.log("mailbox auto-discarded pending " .. id .. " of " .. username .. " (" .. tostring(verdict.saveProof) .. ")")
    return true
end

-- ---------- login reconciliation of list-out (rule three rows 4-6) ----------

-- pendingOuts[opId] = { protocol = 2, origins = { {src, unit (token)?, nativeId, mailId?, owner?,
-- epoch?, seq?, parentMailId?, srcRef?}, ... }, itemIds, qty, lotQty, snapshot, price, kind,
-- seq, epoch, at } plus the kind's own fields (an auction's minutes, or hours on a record written
-- before minutes; sku/unitPrice/unitQty/count/txRequestId).
-- ECRecovery judges each record against the world, the receipts and one inventory snapshot;
-- this applies the verdict. Returns changed, handledKeys (the unit keys this pass owns).
-- The table itself is the client's (ObjectModDataPacket.java:61): a key this server never writes
-- (not a string) is dropped, a table larger than any server path can fill is one record and is
-- not judged, and records for operations with no receipt behind them are opened at a bounded
-- rate - the rest fold into one pend:overflow record (R.claimedHoldRoom).
reconcileOuts = function(player, p, scan, username)
    local Mk, changed, handled = S.Market, false, {}
    local pending, junk, count = {}, {}, 0
    local room, hourly, overflow = nil, nil, 0
    for _ in pairs(p.pendingOuts) do count = count + 1 end
    if count > R.PENDING_MAX then
        -- beginOut refuses past the cap, the insurance loop stops at it and carryOver only fills
        -- a fresh character: no server path writes a table this size, and none of it is parsed
        R.holdUpdate(username, "pend:oversized", "pending_table_oversized", { qty = count })
        return false, handled
    end
    R.resolveHold(username, "pend:oversized", "bounded")
    for id, record in pairs(p.pendingOuts) do
        if type(id) ~= "string" then
            junk[#junk + 1] = id
        else
            local epoch, seq = EC.parseId(id)
            pending[#pending + 1] = { id = id, record = record, epoch = tonumber(epoch) or math.huge, seq = seq or math.huge }
        end
    end
    if #junk > 0 then
        for _, id in ipairs(junk) do p.pendingOuts[id] = nil end
        X.emit("ledger.anomaly", { kind = "mailbox", username = username, resolution = "pending-key-dropped", count = #junk })
        changed = true
    end
    EC.sortSafe(pending, function(a, b) return a.epoch == b.epoch and a.seq < b.seq or a.epoch < b.epoch end)
    for _, value in ipairs(pending) do
        local id, pend = value.id, value.record
        -- this pass is the repair pass, so a cold proof read may resume it when it completes
        local verdict = R.judgePending(username, id, pend, scan, { resume = true, player = player })
        for key in pairs(verdict.keys) do handled[key] = true end
        local holding = false
        if verdict.action == "removeOriginal" then
            local removed = true
            for _, row in ipairs(verdict.present) do
                local unit = row.stamp and row.stamp.unit or row.nativeId
                if not R.removeUnit(username, "unit:" .. id .. ":" .. tostring(unit), row, { opId = id, unit = unit }) then
                    removed = false
                end
            end
            if removed then
                if verdict.clear then p.pendingOuts[id] = nil end
                anomaly(username, id, "removed-listed-original", { qty = #verdict.present })
            else holding = true end
            changed = true
        elseif verdict.action == "clear" or verdict.action == "cancel" then
            p.pendingOuts[id] = nil
            R.releaseOut(id)
            R.resolveHold(username, "abort:" .. id, "returned")
            if verdict.reason == "item_present" then anomaly(username, id, "pending-cleared-item-present")
            elseif verdict.action == "cancel" then anomaly(username, id, "pending-cancelled-upstream", { qty = verdict.total }) end
            changed = true
        elseif verdict.action == "restore" or verdict.action == "partial" then
            -- Everything this branch rebuilds comes from the server's own journal record, which
            -- the judge has already matched to this operation's commit point. The player's
            -- pending is what made the server look for it and nothing else: its currency, price,
            -- quantity, snapshot and origins are never copied into the restore (report CORE-H1).
            local proof = verdict.replay
            if type(proof) ~= "table" then
                R.hold(username, "pend:" .. id, "proof_required", { opId = id })
                holding = true
            else
            local admitted, admissionError = R.reserveOut(username, id)
            if not admitted then
                R.hold(username, "pend:" .. id, admissionError, { opId = id, qty = proof.qty })
                holding = true
            else
                local partial = verdict.action == "partial"
                local returning = partial or proof.kind == "return"
                local record = R.copyReplay(proof)
                R.markProven(record)
                if partial then
                    -- a return of a return keeps the kind the goods first left as: a buy order's
                    -- lot or a goods-paid delivery has no price or currency on any later round
                    record.originalKind, record.kind = proof.kind == "return" and proof.originalKind or proof.kind, "return"
                    record.origins, record.qty, record.lotQty = verdict.validOrigins, verdict.valid, verdict.valid
                end
                local ok, info
                -- the new commit point has to come after the journal's own successor, never
                -- after an ancestor the pending happened to match
                local successor = tonumber(verdict.serverSeq) or 0
                local recorded = tonumber(proof.seq) or 0
                S.bumpSeq(successor > recorded and successor or recorded)
                if returning then
                    local snapshot = record.snapshot
                    -- the letter says what the goods were worth and in which currency: a
                    -- record whose currency cannot be proved is held, never mailed back with a
                    -- price in a guessed one (spec contract 13). A buy order's escrowed lot
                    -- ("wanted") and a delivery paid in goods ("fill" with no price) never had a
                    -- price or a currency: they come back as goods only.
                    local goodsOnly = (record.originalKind == "wanted" or record.originalKind == "fill") and record.price == nil
                    local currency = nil
                    if not goodsOnly then currency = L.normalizeRecord(record, L.TRUST_SERVER) end
                    if currency == nil and not goodsOnly then
                        info = { reason = "currency_unknown" }
                    elseif type(snapshot) == "table" and type(snapshot.type) == "string" and record.qty >= 1 then
                        local entry, err = M.add(S.accountOf(username), { kind = "return", item = snapshot.type,
                            qty = record.qty, price = record.price, currency = currency,
                            snapshot = snapshot, listingId = id }, record.returnMailId)
                        if entry then
                            record.returnMailId = entry.id
                            ok, info = true, { mailId = entry.id, reason = "return" }
                        else info = { reason = err } end
                    else info = { reason = "partial_unbuildable" } end
                else
                    ok, info = Mk.restoreFromPending(username, id, record)
                    if ok and type(info) == "table" and info.mailId then
                        record.originalKind, record.kind, record.returnMailId = record.kind, "return", info.mailId
                    end
                end
                if ok then
                    local ref = type(info) == "table" and (info.mailId or info.txId) or id
                    -- the marker only authorises this call; what the save keeps is the record
                    R.stripProven(record)
                    local committed, err = R.finishOut(username, id, record, record.kind, ref or id)
                    if committed then
                        p.pendingOuts[id] = record
                        anomaly(username, id, partial and "partial-returned" or "listing-restored",
                            { qty = record.qty, price = record.price, kind = record.kind, mailId = record.returnMailId })
                    else
                        R.hold(username, "pend:" .. id, err, { opId = id, qty = record.qty })
                        holding = true
                    end
                else
                    R.releaseOut(id)
                    R.hold(username, "pend:" .. id, type(info) == "table" and info.reason or "restore_failed",
                        { opId = id, qty = proof.qty })
                    holding = true
                end
                changed = true
            end
            end
        elseif verdict.action == "hold" and verdict.reason == "pending_not_in_save" and verdict.autoDiscard == true
            and autoDiscard(player, username, id, pend, verdict) then
            p.pendingOuts[id] = nil
            changed = true
        elseif verdict.action == "hold" then
            local key = "pend:" .. id
            local prev = R.heldRecord(username, key)
            if (prev == nil or prev.resolvedAt ~= nil) and R.receipt(id) == nil then
                if room == nil then room, hourly = R.claimedHoldRoom(username) end
                if room > 0 then room, hourly.n = room - 1, hourly.n + 1
                else key, overflow = "pend:overflow", overflow + 1 end
            end
            if key == "pend:overflow" then
                R.holdUpdate(username, key, "pending_overflow", { qty = overflow })
            else
                local shown = type(pend) == "table" and pend or {}
                R.holdUpdate(username, key, verdict.reason, { opId = id, kind = shown.kind,
                    qty = tonumber(shown.qty), price = tonumber(shown.price), item = verdict.item,
                    ids = verdict.ids, vanished = verdict.vanished, found = verdict.found, absent = verdict.absent,
                    epoch = shown.epoch, seq = tonumber(shown.seq), outcome = verdict.outcome })
            end
            holding = true
        end
        if not holding then R.resolveHold(username, "pend:" .. id, verdict.action) end
    end
    if overflow == 0 then R.resolveHold(username, "pend:overflow", "bounded") end
    return changed, handled
end

-- ---------- death (rule five, part one) ----------

-- The login whose bookkeeping a death or a new character of this seat is: the binding verdict,
-- or - only for marking, which withholds and never settles - the seat's own name (Id.seatName).
-- Second value: true when that name is not a verified identity.
local function bookkeepingLogin(player)
    local ok, login = pcall(S.login, player)
    if ok and type(login) == "string" then return login, false end
    local Id = S.Identity
    local okSeat, name = pcall(function() return Id and Id.seatName(player) or nil end)
    if okSeat and type(name) == "string" then return name, true end
    return nil
end

-- Once per object (R.session(...).died; the event may also come after R.unsettledDeaths took it).
-- A verified seat's death settles its claims and starts a new life; an unverified seat's only
-- marks them (markUnverifiedDeath), and its pendingOuts - client data - do not travel on.
function M.onDeath(character)
    if not md or not instanceof(character, "IsoPlayer") or not S.storageActive() then return end
    local username, unverified = bookkeepingLogin(character)
    if username == nil then return end
    local session = R.session(character)
    if session.died then return end
    session.died = true
    if unverified then
        markUnverifiedDeath(username, nil)
        return
    end
    local okData, data = pcall(function() return character:getModData()[EC.PLAYER_MODDATA_KEY] end)
    if okData and type(data) == "table" and type(data.pendingOuts) == "table" then
        -- the table is the client's: only what a server path could have written travels on
        local copy, n = {}, 0
        for id, pend in pairs(data.pendingOuts) do
            if n < R.PENDING_MAX and type(id) == "string" and type(pend) == "table" then copy[id] = pend n = n + 1 end
        end
        if n > 0 then
            carryOver[username] = copy
            X.emit("player.died", { username = username, pendingOuts = n })
        end
    end
    settleDeath(username, nil, session)
end

-- Keyed by login on both sides (the death above): the new character is named with the
-- connection's login and built with seat index 0 (CreatePlayerPacket.java:288-301).
-- A new character can also be made without a death (CreatePlayerPacket.java:179-305 does not ask
-- whether the old one died, and :302-303 writes the zero-hour character to players.db at once),
-- and the event carries no seat: the event object is a temporary one, never given a player index
-- (:288-303), so a split-screen seat's character fires it under the main login too. So nothing is
-- settled here and no life starts - the claimed letters are marked with the session of the
-- main-seat object online right now (`true` with nobody online), alive or not: a crash may load
-- that written row. A save that predates a marked claim is refused its redelivery
-- (redeliverMissing); a later object of this login whose save holds the claim spends the mark.
-- The cost: a split-screen character made beside a living main seat refuses that main seat's
-- older save (V3) its redelivery - one redelivery-refused event with the item and quantity.
function M.onNewGame(player)
    if not md or not S.storageActive() then return end
    local username, unverified = bookkeepingLogin(player)
    if username == nil then return end
    local current = S.onlineLogin(username)
    markLetters(username, current and current ~= player and R.session(current).sid or true,
        unverified and "unverified" or nil)
    local pending = not unverified and carryOver[username] or nil
    if not pending then return end
    carryOver[username] = nil
    local p = R.playerData(player)
    for id, pend in pairs(pending) do p.pendingOuts[id] = pend end
    R.transmit(player)
end

-- ---------- retention ----------

-- A generation zero letter is the only surviving record of what an old delivery was: it cannot
-- be rebuilt, there will never be more of them, and pruning one before its units are named
-- destroys the evidence a binding needs. It is kept while it still owes a slot no binding has
-- taken and no transfer has consumed; once every slot is named it prunes like any other claimed
-- letter. Protocol 2 retention is untouched.
local function gen0Pending(entry)
    if entry.gen0 ~= true or entry.gen0Closed == true then return false end
    local taken = type(entry.outUnits) == "table" and entry.outUnits or nil
    local units = type(entry.units) == "table" and entry.units or {}
    for i = 1, #units do
        local t = units[i]
        if t == entry.id .. "#" .. tostring(i) and not (taken and taken[t] ~= nil) then return true end
    end
    entry.gen0Closed = true
    return false
end

-- ---------- proof reads that finished after a repair pass (recovery-proof contract) ----------
--
-- A rollback that has to be rebuilt waits for the server's own journal line, and that read is
-- bounded per tick: the reconcile that needed it answered `journal_pending` and kept the record
-- untouched. When the read completes, the account is queued here and judged again on the NEXT
-- tick - against the world and the player as they are then, never against the verdict the read
-- started from. Nothing is applied inside the journal callback, so a busy reader can never
-- recurse back into a reconcile.
--
-- The same journal is also read when an administrator merely looks at a record. Such a read
-- leaves no resume ticket (R.judgePending only takes one for a caller that passed `resume`), and
-- without a ticket its completion notice updates nothing here: looking at a held operation must
-- never quietly become the instruction to repair it.
M.READY_MAX = 64
local readyQueue, readyCount = {}, 0

local function noteProofReady(username)
    if type(username) ~= "string" or username == "" then return end
    if not R.hasProofTicket(username) then return end
    if readyQueue[username] then return end
    if readyCount >= M.READY_MAX then
        EC.log("mailbox proof queue full; " .. username .. " will be judged at the next login")
        return
    end
    readyQueue[username] = true
    readyCount = readyCount + 1
end

local function drainProofReady()
    if readyCount == 0 then return end
    local names = {}
    for name in pairs(readyQueue) do names[#names + 1] = name end
    readyQueue, readyCount = {}, 0
    for _, name in ipairs(names) do
        -- identity is re-established here: the answer is only applied to the player who is
        -- actually online under that name now, and to their current save.
        --
        -- The ticket is retired AFTER that pass, never before: the pass is the one that needs
        -- to know what this server could see when the read started, and clearing first made
        -- that comparison read an empty memory (report: the read window duplication). `mark` is
        -- taken before the pass, so a ticket the pass took anew - a read that still has to
        -- finish - survives the retirement.
        local mark = R.proofMark()
        local player = S.onlineLogin(name)
        local ok, err = true, nil
        if player then
            ok, err = pcall(M.reconcile, player)
        end
        R.clearProofTickets(name, mark)
        if not ok then
            EC.log("mailbox reconcile after a proof read failed for " .. name .. ": " .. tostring(err))
        end
    end
end

-- ---------- reconcile while online (a save watermark moved) ----------
--
-- A save confirmation (the companion's or the world file's) lets the transfer side settle, but
-- the evidence is only cleared by M.reconcile. Waiting for the next login would keep a player
-- who stays online at the pending and receipt bounds, so every time a watermark moves the online
-- logins that may have something to settle are queued and reconciled one per tick, the same pass
-- a login runs. The pass itself asks R.transferVerdict, so a needless pass changes nothing.
-- A queue with explicit head and tail: once its head is taken the table has a hole at the front,
-- and Kahlua's length of such a table is 0 (KahluaTableImpl.len), so `#` is never used on it.
local watermarkQueue, watermarkSet, watermarkHead, watermarkTail = {}, {}, 1, 0

-- A dead object is skipped: until the next character exists its pending records are in
-- carryOver, and a pass on the corpse would read them as gone.
local function isDead(player)
    local ok, dead = pcall(function() return player:isDead() end)
    return not ok or dead == true
end

local function queueOnline()
    S.forEachOnline(function(player)
        local login = S.login(player)
        if login == nil or watermarkSet[login] or isDead(player) or not R.session(player).reconciled then return end
        -- (the player's own table only decides whether a pass is worth running, never its outcome)
        if R.openReceiptCount(login) == 0 and EC.countKeys(R.playerData(player).pendingOuts) == 0 then return end
        watermarkSet[login] = true
        watermarkTail = watermarkTail + 1
        watermarkQueue[watermarkTail] = login
    end)
end
S.onWatermark(queueOnline)

local function drainWatermark()
    if watermarkHead > watermarkTail then return end
    local login = watermarkQueue[watermarkHead]
    watermarkQueue[watermarkHead], watermarkSet[login] = nil, nil
    watermarkHead = watermarkHead + 1
    if watermarkHead > watermarkTail then watermarkQueue, watermarkSet, watermarkHead, watermarkTail = {}, {}, 1, 0 end
    local player = S.onlineLogin(login)
    if player == nil or isDead(player) or not R.session(player).reconciled then return end
    local ok, err = pcall(M.reconcile, player)
    if not ok then EC.log("mailbox reconcile after a save watermark failed for " .. login .. ": " .. tostring(err)) end
end

-- ponytail: walks every owner once a minute; index by claimedAt if thousands of owners hurt.
function M.onTick()
    if not md then return end
    local ms = EC.now()
    -- a new player object gets its session on the first tick it is online (h0 within one tick
    -- of the save as loaded) and its first-sighting pass as soon as its login is verified
    R.observeSessions(M.firstSight)
    -- proof reads are drained every tick; the retention walk stays on its own minute clock
    drainProofReady()
    drainWatermark()
    if ms - lastPrune < M.PRUNE_EVERY_MS then return end
    lastPrune = ms
    R.pruneSessions(settleUnseenDeath)
    for username, o in pairs(md.mailbox.byOwner) do
        local dead = {}
        local left = 0
        for id, e in pairs(o.entries) do
            if (e.state == "claimed" or e.state == "settled") and ms - (e.claimedAt or e.at or 0) > M.CLAIMED_TTL_MS
                and not gen0Pending(e) then
                dead[#dead + 1] = id
            else
                left = left + 1
            end
        end
        for _, id in ipairs(dead) do o.entries[id] = nil end
        if left == 0 then md.mailbox.byOwner[username] = nil end
    end
    R.prune(ms)
end

-- ---------- commands ----------

-- The mailbox replies share one view: the rows, how many of them there are and the slot usage,
-- so the page redraws from a single source. Every listed letter is claimable (see M.list).
local function fillView(res, username)
    local entries = M.list(username)
    res.entries, res.ready = entries, #entries
    res.unclaimed = M.unclaimed(username)
    res.usage = M.usage(username)
    return res
end

S.handlers["mail.list"] = function(player, args)
    local res = fillView({}, S.principal(player))
    res.atTerminal = T.near(player)
    res.requestId = type(args.requestId) == "string" and #args.requestId <= 96 and args.requestId or nil
    S.reply(player, "mail.list", res)
end

S.handlers["mail.claim"] = function(player, args)
    local res
    if not T.near(player) then
        res = { ok = false, error = "not_at_terminal" }
    else
        res = M.claim(player, type(args) == "table" and args.mailId or nil)
    end
    res.requestId = type(args) == "table" and args.requestId or nil
    fillView(res, S.principal(player))
    S.reply(player, "mail.claim", res)
end

-- mail.claimAll { mailIds, requestId }: the batch the client drives one chunk at a time.
S.handlers["mail.claimAll"] = function(player, args)
    local requestId = type(args) == "table" and type(args.requestId) == "string" and args.requestId ~= "" and #args.requestId <= 96 and args.requestId or nil
    local res
    if not requestId then
        res = { ok = false, error = "invalid_args" }
    elseif not T.near(player) then
        res = { ok = false, error = "not_at_terminal" }
    else
        res = M.claimAll(player, type(args) == "table" and args.mailIds or nil)
    end
    res.requestId = requestId
    fillView(res, S.principal(player))
    S.reply(player, "mail.claimAll", res)
end

-- The client's first command after login is `hello`: reconcile right there (A18 shape).
local prevHello = S.handlers.hello
S.handlers.hello = function(player, args)
    prevHello(player, args)
    local ok, err = pcall(M.reconcile, player)
    if not ok then
        EC.log("mailbox reconcile failed for " .. S.claimedName(player) .. ": " .. tostring(err))
    elseif err == false then
        -- The pass itself said it could not read what it had to judge; the account is held and
        -- the status reply already said so, but the line in the log is what an operator sees.
        EC.log("mailbox reconcile incomplete for " .. S.claimedName(player) .. ": read_failed")
    end
end

-- A letter written before unit tokens existed has no `units` at all. Marking it once, here,
-- is what lets the retention above tell "old evidence a binding still needs" from "a claimed
-- letter whose TTL ran out", and minting its placeholders gives the binding the slots to take.
-- The same pass names the currency of a letter that carries a price from the single-currency
-- days (spec contract 13): a letter is not a payment, so this only fixes what the row says the
-- goods were worth; a letter with no price has no currency to name, and one that carries the
-- schema mark without a usable currency is left exactly as it is.
-- One pass over a bounded mailbox per server start; letters that already have tokens and a
-- currency are left exactly as they are.
local function markGen0(root)
    for _, o in pairs(root.mailbox.byOwner) do
        for _, entry in pairs(o.entries) do
            if entry.gen0 == nil and type(entry.units) ~= "table" and (tonumber(entry.qty) or 0) > 0 then
                entry.gen0 = true
                letterUnits(entry)
            end
            if entry.currency == nil and entry.tradeSchema == nil and tonumber(entry.price) ~= nil then
                L.normalizeRecord(entry, L.TRUST_SERVER)
            end
        end
    end
end

-- The claims a world rollback forgot, read back from the ledger of every epoch the history still
-- judges (R.verdict "rolledback" = above the seq the next start loaded), once per start and
-- before any player is online. Every lost claim of a letter is kept (keyed by its commit point,
-- at most M.LOST_PER_LETTER, then the letter is marked over and judged claimed): a first claim
-- a crash excluded and a later legitimate claim of the same letter are both evidence, and only
-- all of them excluded leaves the letter ready. Idempotent: a record keeps what it learnt
-- (excluded) for as long as its epoch is judged.
local function noteLost(row, epoch, s)
    local h = tonumber(row.h)
    if type(row.m) ~= "string" or h == nil then return end
    local lost = R.lostClaims(row.l, false)
    local rec = lost and lost[row.m] or nil
    local fresh = rec == nil
    if fresh then
        rec = { l = row.l, o = type(row.o) == "string" and row.o or nil, claims = {}, n = 0,
            p = type(row.p) == "string" and row.p or nil }
        if type(row.u) == "table" then
            rec.u = {}
            for _, t in ipairs(row.u) do if type(t) == "string" then rec.u[#rec.u + 1] = t end end
        end
        local entry, parent = lostTarget(rec, row.m)
        if entry == nil and parent == nil then return end
    end
    local key = tostring(epoch) .. ":" .. tostring(s)
    if rec.claims[key] ~= nil then return end
    if rec.n >= M.LOST_PER_LETTER then
        if not rec.over then rec.over, rec.judged = true, nil end
        return
    end
    rec.claims[key] = { s = s, e = epoch, h = h, life = tonumber(row.life) or 0 }
    rec.n, rec.judged = rec.n + 1, nil
    if fresh then R.lostClaims(row.l, true)[row.m] = rec end
end

-- A ledger file that could not be read to its end leaves its epoch as a gap (R.ledgerGap): what
-- was lost up to it is unknown, so letters minted up to it are not handed over and transfers
-- committed up to it are not rebuilt by themselves (both say why) until it leaves the history.
local function harvestLedger()
    local J = S.RecoveryJournal
    if J == nil or type(J.eachLedgerRow) ~= "function" then return end
    local judged, gaps = {}, {}
    harvestedMarks = {}
    B.begin(md.meta)
    for _, h in ipairs(md.meta.history) do
        judged[h.epoch] = true
        local complete, why, torn = J.eachLedgerRow(h.epoch, function(row)
            local s = tonumber(row.s)
            if s == nil or type(row.l) ~= "string" or row.l == "" or R.verdict(h.epoch, s) ~= "rolledback" then return end
            if row.k == "claim" then
                B.claim(h.epoch, row)
                noteLost(row, h.epoch, s)
            elseif row.k == "start" then
                R.harvestStart(row.l, { e = h.epoch, s = s, h = tonumber(row.h), life = tonumber(row.life) or 0,
                    seen = tonumber(row.sn) })
            elseif row.k == "life" then R.raiseLife(row.l, tonumber(row.life))
            elseif row.k == "brk" then
                local prev = harvestedMarks[row.l]
                if prev == nil or R.later(h.epoch, s, prev.e, prev.s) then harvestedMarks[row.l] = { e = h.epoch, s = s } end
            end
        end, h.loadedSeq)
        B.endEpoch(h.epoch, complete, torn)
        if not complete then
            gaps[h.epoch] = why or "incomplete"
            EC.log("recovery ledger " .. tostring(h.epoch) .. " incomplete (" .. tostring(why)
                .. "): letters and transfers up to it wait for an administrator")
            X.emit("ledger.anomaly", { kind = "recovery", resolution = "ledger-incomplete", epoch = h.epoch, reason = why })
        end
    end
    R.setLedgerGaps(gaps)
    -- a mark the rollback forgot goes back on the claims that were already there when it was set
    -- (the claim's own commit point before the mark's), once per mark: a later save that spent it
    -- keeps it spent (brkE/brkS), unless that too was rolled back
    for login, mark in pairs(harvestedMarks) do
        local n = 0
        for _, entry in ipairs(claimedLetters(login)) do
            local ce = entry.claimEpoch or (type(entry.claimSess) == "string" and EC.parseId(entry.claimSess)) or nil
            local done = entry.brkE ~= nil and not R.later(mark.e, mark.s, entry.brkE, entry.brkS)
            if not done and R.later(mark.e, mark.s, ce, entry.claimSeq) then
                entry.lifeBreak, entry.brkE, entry.brkS = entry.lifeBreak or true, mark.e, mark.s
                n = n + 1
            end
        end
        if n > 0 then
            X.emit("ledger.anomaly", { kind = "mailbox", username = login, resolution = "lifebreak-restored", count = n })
        end
    end
    R.trimStarts()
    local emptied = {}
    for login, lost in pairs(md.recovery.lost) do
        local aged = {}
        for mailId, rec in pairs(lost) do
            local keys = {}
            for key, c in pairs(type(rec) == "table" and type(rec.claims) == "table" and rec.claims or {}) do
                if type(c) ~= "table" or not judged[c.e] then keys[#keys + 1] = key end
            end
            for _, key in ipairs(keys) do rec.claims[key], rec.n = nil, math.max(0, (rec.n or 1) - 1) end
            if type(rec) ~= "table" or type(rec.claims) ~= "table" or (rec.n == 0 and not rec.over) then
                aged[#aged + 1] = mailId
            end
        end
        for _, mailId in ipairs(aged) do lost[mailId] = nil end
        if EC.countKeys(lost) == 0 then emptied[#emptied + 1] = login end
    end
    for _, login in ipairs(emptied) do md.recovery.lost[login] = nil end
end

function M.init(root)
    md = root
    md.mailbox = md.mailbox or { byOwner = {}, unclaimed = 0 }
    lastPrune = 0
    readyQueue, readyCount = {}, 0
    markGen0(md)
    harvestLedger()
    -- one consumer of the journal's completion notice, registered once the whole module set is
    -- loaded. Without it a proof read would finish with nobody to judge it again, so its absence
    -- is said out loud rather than waited on.
    local J = S.RecoveryJournal
    if J ~= nil and type(J.onReady) == "function" then
        J.onReady(function(username) noteProofReady(username) end)
    else
        EC.log("recovery journal notifications unavailable: proofs will be judged at the next login")
    end
end

S.Mailbox = M
S.onInit(M.init)
S.addTick(M.onTick)
Events.OnCharacterDeath.Add(M.onDeath)
Events.OnNewGame.Add(M.onNewGame)
return M
