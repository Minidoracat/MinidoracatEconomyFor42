-- Skateboard deliveries only. A part link locates a candidate; it is not a claim stamp.
if not MinidoracatEconomy or not MinidoracatEconomy.Recovery then
    require "MinidoracatEconomy/ECRecovery"
end
local EC = MinidoracatEconomy
local S, R, X = EC.Server, EC.Recovery, EC.Export
if not S or not S.AUTHORITY then return end

local B = { TYPE = "Skateboard.Skateboard" }
S.BoardDelivery = B
local WHEELS, TRUCKS, DECK = "SkateboardWheels", "SkateboardTrucks", "SkateboardDeck"
local proofs, byMail, lastGap

local function path(epoch)
    return X.ROOT .. "/recovery/parts/" .. epoch .. ".json"
end

-- Link before the inventory send. The final letter (including a split child) is known only
-- after AddItem and the containment checks; only then is the private record committed.
function B.link(board, unit)
    for _, part in ipairs(S.Codec.fittedParts(board)) do
        part:getModData()[S.Codec.PART_LINK] = { unit = unit, slot = part:getPartType() }
    end
end

local function integer(n)
    return type(n) == "number" and n == math.floor(n) and n >= -2147483648 and n <= 2147483647
end

local function valid(p, realm)
    if type(p) ~= "table" or p.version ~= 1 or p.realm ~= realm or not EC.parseId(p.mail)
        or type(p.unit) ~= "string" or not EC.parseId(string.match(p.unit, "^([^#]+)#%d+$"))
        or type(p.login) ~= "string" or type(p.owner) ~= "string"
        or not integer(p.boardId) or type(p.claimSeq) ~= "number" or type(p.parts) ~= "table"
        or #p.parts < 1 or #p.parts > S.Codec.PARTS_MAX then return false end
    local seen = { [p.boardId] = true }
    for _, item in ipairs(p.parts) do
        if type(item) ~= "table" or type(item.slot) ~= "string" or type(item.type) ~= "string"
            or not integer(item.id) or seen[item.id] or seen[item.slot] then return false end
        seen[item.id], seen[item.slot] = true, true
    end
    return seen[DECK] == true and EC.countKeys(p.parts) == #p.parts
end

local function write(entry, boards)
    local file, realm = path(entry.claimEpoch), S.modData().meta.realmId
    local complete = true
    for _, board in ipairs(boards) do
        local parts = {}
        local unit = R.stampOf(board).unit
        for i, part in ipairs(S.Codec.fittedParts(board)) do
            local link = part:getModData()[S.Codec.PART_LINK]
            if not link or link.unit ~= unit or link.slot ~= part:getPartType() then error("incomplete board link") end
            parts[i] = { slot = link.slot, id = R.nativeId(part), type = part:getFullType() }
        end
        local record = { version = 1, realm = realm, claimSeq = entry.claimSeq, mail = entry.id,
            login = entry.claimLogin, owner = entry.owner, unit = unit, boardId = R.nativeId(board), parts = parts }
        -- Legacy snapshots can rebuild bare. Do not poison the rest of a batch with an empty board.
        if valid(record, realm) then X.enqueue(file, EC.jsonEncode(record)) else complete = false end
    end
    local fence = X.readFence({ file })
    X.flushPath(file)
    return complete and X.fenceStatus(fence)
end

function B.record(entry, boards)
    if boards[1]:getFullType() ~= B.TYPE then return end
    local ok, written = pcall(write, entry, boards)
    if not ok or not written then
        EC.log("board delivery evidence incomplete: " .. entry.id)
        X.emit("ledger.anomaly", { kind = "mailbox", mailId = entry.id, resolution = "board-proof-incomplete" })
    end
end

-- A throwing Java reader can return zero values, unlike EOF (one nil).
local function line(...)
    if select("#", ...) ~= 1 then error("incomplete board file") end
    return ...
end

local function loadEpoch(meta, epoch)
    local file = path(epoch)
    local reader = getFileReader(file, false)
    if not reader then return cacheFileExists(file) == false end
    local ok = pcall(function()
        while true do
            local text = line(reader:readLine())
            if text == nil then break end
            local p = EC.jsonDecode(text)
            if not valid(p, meta.realmId) then error("invalid board record") end
            if S.isRolledBack(epoch, p.claimSeq) then
                local root = string.match(p.unit, "^([^#]+)#%d+$")
                p.epoch, p.root = epoch, root
                if proofs[p.unit] then proofs[p.unit].conflict = true
                else
                    proofs[p.unit] = p
                    local group = byMail[p.mail] or {}
                    byMail[p.mail] = group
                    group[#group + 1] = p
                end
            end
        end
    end)
    reader:close()
    return ok
end

local function gap(epoch)
    EC.log("board recovery file incomplete: " .. epoch)
    lastGap = math.max(lastGap or 0, tonumber(epoch) or math.huge)
end

function B.begin(meta)
    proofs, byMail, lastGap = {}, {}, nil
    for _, h in ipairs(meta.history) do
        local ok, complete = pcall(loadEpoch, meta, h.epoch)
        if not ok or not complete then gap(h.epoch) end
    end
end

-- Join only against actual claims from the private rollback ledger, not surviving mail or
-- objects reattached to a parent. A later claim can supersede the same unit.
function B.claim(epoch, row)
    if row.p and type(row.u) == "table" then
        for _, token in ipairs(row.u) do
            local p = proofs[token]
            if p and p.mail ~= row.m then p.conflict = true end
        end
    end
    local group = byMail[row.m]
    if not group then return end
    for _, p in ipairs(group) do
        local matches = row.p == nil and p.root == row.m
        if row.p == p.root and type(row.u) == "table" then
            for _, unit in ipairs(row.u) do if unit == p.unit then matches = true; break end end
        end
        if matches then
            if p.confirmed or epoch ~= p.epoch or row.s ~= p.claimSeq or row.l ~= p.login or row.o ~= p.owner
                or type(row.life) ~= "number" or not tonumber(row.h) then p.conflict = true
            else p.confirmed, p.parent = true, row.p end
        end
    end
end

function B.endEpoch(epoch, complete, torn)
    if not complete or torn then gap(epoch) end
end

local function rolled(id)
    local epoch, seq = EC.parseId(id)
    local _, why = S.Mailbox.findEntry(id)
    return why == "missing" and S.isRolledBack(epoch, seq)
end

local function unique(scan, id)
    local loose, on = scan.byId[id], scan.fitted[id]
    if loose and on then return nil end
    local rows = loose or on
    if rows and #rows == 1 and not rows[1].gone then return rows[1] end
end

local function transferred(item)
    local origin = R.originOf(item)
    if not origin then return true end
    local op, _, state = R.consumer(origin)
    return op ~= nil or state ~= nil
end

-- The two indexes include loose parts in bags and parts fitted to another board. Count
-- competing links once per scan, including links with a different native id.
local function links(scan)
    if scan.boardLinks then return scan.boardLinks end
    local result = {}
    local function index(rows)
        for _, row in ipairs(rows) do
            local item = row.item
            if not row.gone and (not item.hasModData or item:hasModData()) then
                local tag = item:getModData()[S.Codec.PART_LINK]
                if type(tag) == "table" and proofs[tag.unit] and type(tag.slot) == "string" then
                    local slots = result[tag.unit] or {}
                    result[tag.unit] = slots
                    if slots[tag.slot] then slots[tag.slot] = true else slots[tag.slot] = row end
                end
            end
        end
    end
    for _, rows in pairs(scan.byId) do index(rows) end
    for _, rows in pairs(scan.fitted) do index(rows) end
    scan.boardLinks = result
    return result
end

local function plan(login, scan, row, player)
    local stamp, board = row.stamp, row.item
    local p = proofs[stamp.unit]
    -- Unlike redelivery, this reclaims identified objects, not a claim inferred from character hours.
    if not p or not p.confirmed or p.conflict or p.login ~= login
        or (lastGap and (tonumber(p.epoch) or 0) <= lastGap)
        or p.owner ~= S.accountOf(login) or p.owner ~= stamp.owner or p.mail ~= stamp.mailId or p.parent ~= stamp.parentMailId
        or p.epoch ~= stamp.epoch or p.claimSeq ~= stamp.seq or stamp.proto ~= R.PROTOCOL or row.duplicate
        or not rolled(p.mail) or not rolled(p.root) or unique(scan, p.boardId) ~= row
        or R.removalBlock(row, nil) or transferred(board) then return end
    local version = string.match(getCore():getVersion(), "^%S+")
    if version ~= "42.22.2" and version ~= "42.23.0-RC4" then return end
    local candidates = links(scan)[p.unit]
    if not candidates or EC.countKeys(candidates) ~= #p.parts then return end
    local originals, moves, weight, coveredBy = {}, {}, 0, nil
    for _, expected in ipairs(p.parts) do
        local slot, r = expected.slot, unique(scan, expected.id)
        if not r or candidates[slot] ~= r or r.fullType ~= expected.type or r.stamp or transferred(r.item)
            or r.item:getPartType() ~= slot then return end
        originals[slot] = r.item
        if r.host then
            if r.host:getWeaponPart(slot) ~= r.item then return end
            if r.host ~= board then
                local host = unique(scan, R.nativeId(r.host))
                if not host or host.item ~= r.host or host.fullType ~= B.TYPE or R.removalBlock(host, nil)
                    or not r.host:getWeaponPart(DECK) or transferred(r.host)
                    or (slot ~= WHEELS and slot ~= TRUCKS) then return end
                if slot == TRUCKS then coveredBy = r.host:getWeaponPart(WHEELS) end
                if slot == WHEELS then table.insert(moves, 1, r) else moves[#moves + 1] = r end
            end
        else
            if R.removalBlock(r, nil) then return end
            moves[#moves + 1] = r
        end
    end
    if coveredBy and coveredBy ~= originals[WHEELS] then return end
    local save = {}
    for _, part in ipairs(S.Codec.fittedParts(board)) do
        local slot = part:getPartType()
        if originals[slot] ~= part then
            if slot ~= WHEELS and slot ~= TRUCKS then return end
            local other = unique(scan, R.nativeId(part))
            if not other or other.item ~= part or other.host ~= board or transferred(part) then return end
            weight = weight + S.Mailbox.itemWeight(part)
            if slot == WHEELS then table.insert(save, 1, other) else save[#save + 1] = other end
        end
    end
    if weight > 0 and not player:getInventory():hasRoomFor(player, weight) then return end
    return { save = save, moves = moves, originals = originals }
end

local function audit(login, row, snapshot, admin)
    local stamp = row.stamp
    local id = R.noteReclaim({ username = login, opId = stamp.mailId, item = B.TYPE, unit = stamp.unit, snapshot = snapshot })
    X.audit({ action = "recovery", admin = admin, target = login, field = stamp.mailId, after = "reclaimed",
        item = B.TYPE, qty = 1, reclaimId = id })
end

local function notify(player, r, operation, a, b)
    local function send()
        local ok, err = pcall(operation, a, b)
        if not ok then EC.log("board inventory notification failed: " .. tostring(err)) end
    end
    if r.container ~= player:getInventory() and not player:getCurrentSquare() then S.afterPlaced(player, send)
    else send() end
end

local function putBack(r, inv, board)
    if not r.host then
        if not r.container:contains(r.item) then r.container:AddItem(r.item) end
        return r.container:contains(r.item)
    end
    if r.host == board and inv:contains(r.item) then
        inv:Remove(r.item)
        if inv:contains(r.item) then return false end
    end
    local slot = r.item:getPartType()
    if not r.host:getWeaponPart(slot) then r.host:attachWeaponPart(r.item, true) end
    return r.host:getWeaponPart(slot) == r.item
end

-- Stage with no inventory sends. The board leaves last; undo in reverse if an operation fails.
local function take(login, scan, row, player, action)
    local inv, staged = player:getInventory(), {}
    local snapshot = S.Codec.snapshot(row.item)
    snapshot.parts = {}
    for slot, part in pairs(action.originals) do snapshot.parts[slot] = S.Codec.snapshot(part) end
    if not S.RecoveryJournal.packable(snapshot) then return false end
    local function stage(r, keep)
        staged[#staged + 1] = r
        local part = r.item
        if r.host then
            r.host:detachWeaponPart(part)
            if r.host:getWeaponPart(part:getPartType()) ~= nil then return false end
        else
            r.container:Remove(part)
            if r.container:contains(part) ~= false then return false end
        end
        if keep then return inv:AddItem(part) == part and inv:contains(part) end
        return true
    end
    local ok, taken = pcall(function()
        for _, r in ipairs(action.save) do if not stage(r, true) then return false end end
        for _, r in ipairs(action.moves) do if not stage(r, false) then return false end end
        local defer = row.container ~= inv and not player:getCurrentSquare()
        return R.dropRow(row, defer and player or nil)
    end)
    if not ok or not taken then
        for i = #staged, 1, -1 do
            local restored, present = pcall(putBack, staged[i], inv, row.item)
            if not restored or not present then EC.log("board part restoration unconfirmed: " .. row.stamp.mailId) end
        end
        return false
    end
    -- Another board in this same pass can own a part just returned to the backpack.
    for _, r in ipairs(action.save) do
        scan.byId[r.nativeId], scan.fitted[r.nativeId] = scan.fitted[r.nativeId], nil
        r.host, r.container = nil, inv
    end
    for _, r in ipairs(action.moves) do r.gone = true end
    audit(login, row, snapshot, "SYSTEM")
    for _, r in ipairs(action.save) do notify(player, r, sendAddItemToContainer, inv, r.item) end
    for _, r in ipairs(action.moves) do
        if r.host then notify(player, r, syncHandWeaponFields, player, r.host)
        else notify(player, r, sendRemoveItemFromContainer, r.container, r.item) end
    end
    return true
end

function B.reclaim(login, key, scan, row, player)
    local ok, removed = pcall(function()
        local action = plan(login, scan, row, player)
        return action and take(login, scan, row, player, action)
    end)
    if not ok then EC.log("board reclaim unconfirmed: " .. tostring(removed)) end
    if row.gone then
        R.resolveHold(login, key, "removed")
        return true
    end
    local unit = type(row.stamp.unit) == "string" and row.stamp.unit or row.nativeId
    R.holdUpdate(login, key, "board_unverified", { mailId = row.stamp.mailId, unit = unit,
        nativeId = row.nativeId, item = B.TYPE, qty = 1 })
    return false
end

function B.review(row, rec)
    if not row or not row.stamp or type(rec.unit) ~= "string" or row.fullType ~= B.TYPE
        or row.nativeId ~= rec.nativeId or row.stamp.mailId ~= rec.mailId or row.stamp.durable
        or not rolled(rec.mailId) or R.verdict(row.stamp.epoch, row.stamp.seq) ~= "rolledback"
        or transferred(row.item) then return nil, "recovery_unverified" end
    local blocked = R.removalBlock(row, nil)
    if blocked then return nil, blocked end
    for _, part in ipairs(S.Codec.fittedParts(row.item)) do
        local tag, readable = R.stampOf(part)
        if tag or not readable or not R.nativeId(part) or transferred(part) then return nil, "recovery_unverified" end
    end
    local ok, snapshot = pcall(S.Codec.snapshot, row.item)
    if ok and snapshot and snapshot.parts and snapshot.parts[DECK] and S.RecoveryJournal.packable(snapshot) then
        return snapshot
    end
    return nil, "legacy_item_unreadable"
end

function B.removeReviewed(login, row, rec, admin)
    local snapshot = B.review(row, rec)
    if not snapshot or not R.dropRow(row) then return false end
    audit(login, row, snapshot, admin)
    R.resolveHold(login, rec.key, "removed")
    return true
end
