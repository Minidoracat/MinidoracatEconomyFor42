-- Runs inside the listing-request world in smoke_harness.lua, with the real file reader and tick.
local t = ...
local EC, check, files = t.EC, t.check, t.files()
local R, E, Codec = EC.ListingRequests, EC.ListingExchange, EC.Codec
local DIR = E.DIR .. "/"
local function read(path)
    local f = files[DIR .. path .. ".json"]
    return f and f.lines[1] and assert(EC.jsonDecode(f.lines[1]))
end
local function tick(ms)
    t.advance(ms or 2100)
    E.tick()
end
local function ref(i)
    local c = R.latest(t.types[i])
    return { id = c.id, fullType = c.fullType, rev = c.rev }
end
local function order(id, i)
    return { schema = 1, realm = R.realm, epoch = R.epoch, batchId = id, ruleRev = Codec.ruleRev(),
        expiresAt = EC.now() + 120000, action = "allow", cases = { ref(i) } }
end
local function send(d)
    local path = DIR .. "decisions/" .. d.batchId .. ".json"
    files[path] = { lines = { EC.jsonEncode(d) }, opens = 0 }
    tick()
    tick()
    return read("receipts/" .. d.batchId)
end
local function exported(i)
    for _, c in ipairs(read("requests").cases) do if c.fullType == t.types[i] then return c end end
end
local function pending(i) return R.latest(t.types[i]).status == "pending" end
local function settings()
    local f = files[DIR .. "settings.json"]
    local doc = f and EC.jsonDecode(table.concat(f.lines, "\n"))
    return type(doc) == "table" and doc or nil
end

for i = 1, 4 do assert(t.apply(t.players.fay, t.types[i]).ok) end
tick(31000)
local snap, live = read("requests"), read("live")
check(snap.epoch == R.epoch and snap.generatedAt == live.at and snap.count == #snap.cases and not snap.external
    and exported(1).supporters == 1 and exported(1).status == "pending", "LX-1: live snapshot lists outstanding cases while the decision channel is off")
local text = EC.jsonEncode(snap)
check(not text:find("lq%-") and not text:find('"owner"') and not text:find('"category"') and not text:find('"seen"'),
    "LX-2: no participants, reviewer or private case fields travel with the summary")
check(send(order("disabled", 1)).status == "disabled" and pending(1), "LX-3: channel disabled is a terminal refusal")
local function external(on)
    assert(t.adm(t.admin, { action = "configure", field = "external", value = on, configRev = R.info().configRev }).ok)
end
external(true)
local revoked = order("revoked", 1)
external(false)
external(true)
check(send(revoked).status == "disabled" and pending(1), "LX-21: reopening the host channel does not revive an earlier decision")
tick()
local bad = order("extra", 1)
bad.categories = { "Communications" }
check(send(bad).status == "invalid" and pending(1), "LX-4: extra fields are rejected, not ignored")
bad = order("duplicate", 1)
bad.cases[2] = ref(1)
check(send(bad).status == "invalid" and pending(1), "LX-5: one case cannot occupy two positions")
bad = order("foreign", 1)
bad.realm = "other"
check(send(bad).status == "expired" and pending(1), "LX-6: another realm cannot change this server")
bad = order("expired", 1)
bad.expiresAt = EC.now()
check(send(bad).status == "expired" and pending(1), "LX-7: an elapsed decision cannot execute")
bad = order("stale", 1)
bad.cases[2] = ref(2)
bad.cases[2].rev = bad.cases[2].rev + 1
check(send(bad).status == "conflict" and pending(1) and pending(2) and not Codec.typeAllowed(t.types[1]),
    "LX-8: one stale row rejects the entire decision")
bad = order("rules", 1)
bad.ruleRev = bad.ruleRev .. "0"
check(send(bad).status == "conflict" and pending(1), "LX-9: a different rule revision prevents approval")
local approve = order("allowpair", 1)
approve.cases[2] = ref(2)
assert(t.req(t.players.bob, { action = "support", id = approve.cases[1].id }).ok)
local receipt = send(approve)
check(receipt.status == "applied" and receipt.action == "allow" and #receipt.cases == 2 and exported(1).supporters == 2
    and Codec.typeAllowed(t.types[1]) and Codec.typeAllowed(t.types[2]) and not Codec.typeAllowed(t.types[3]),
    "LX-10: a vote does not invalidate the selection and only the two approved types open")
local original = EC.jsonEncode(receipt)
check(EC.jsonEncode(send(order("allowpair", 3))) == original and pending(3), "LX-11: reused id cannot replace the original outcome")
local deny = order("denyone", 3)
deny.action, deny.reason = "deny", "policy"
local before = Codec.ruleRev()
check(send(deny).status == "applied" and exported(3).reason == "policy" and exported(3).retryAt == exported(3).closedAt + 7 * 86400000
    and before == Codec.ruleRev(), "LX-12: denial keeps the exact cooldown and never edits the whitelist")
local old = order("beforeboot", 4)
t.advance(1000)
t.fire("OnServerStarted")
local result = send(old)
for i = 1, 25 do if result then break end; tick(); result = read("receipts/beforeboot") end
check(result and result.status == "expired" and result.epoch == old.epoch and pending(4), "LX-13: an unhandled batch cannot cross a restart")
check(R.receipt("allowpair").status == "applied" and R.latest(t.types[1]).source == "host" and pending(3) == false,
    "LX-14: successful decisions survive restart independently of the inbox")
local endTime = R.latest(t.types[3]).closedAt + 30 * 86400000
t.setNow(endTime)
E.init()
check(exported(3) and exported(4) and not exported(1), "LX-15: exactly 30 days is included; an older closure is omitted")
t.advance(1)
E.init()
check(not exported(3) and exported(4) and R.latest(t.types[3]).status == "denied", "LX-16: cutoff drops neither a pending request nor game history")

-- Stop after the whitelist reached disk but before the decision's finish record did.
local realCommit = EC.Storage.commit
local missed = false
EC.Storage.commit = function(path, lines, ...)
    if path == R.FILE and lines[1]:find('"op":"finish"', 1, true) then missed = true; return false end
    return realCommit(path, lines, ...)
end
local interrupted = order("interrupted", 4)
local outcome = R.host(interrupted.batchId, interrupted)
EC.Storage.commit = realCommit
check(missed and not outcome and R.locked() and Codec.typeAllowed(t.types[4]), "LX-17: an incomplete finish is not a receipt")
R.init()
check(R.receipt("interrupted").status == "applied" and R.latest(t.types[4]).status == "allowed" and not R.locked(),
    "LX-18: the durable intent completes on restart without performing the whitelist write twice")

-- Exercise the checkpoint with repeated real support changes. A failed checkpoint must leave its prefix intact.
local proposal = assert(t.apply(t.players.fay, t.types[5]))
assert(proposal.ok)
local voter = EC.Server.principal(t.players.bob)
local function toggle()
    local c = R.latest(t.types[5])
    return R.participate(voter, c.id, c.supporters[voter] and "undo" or "support")
end
for i = 1, 512 do if #files[R.FILE].lines >= 512 then break end; assert(toggle()) end
local was = R.latest(t.types[5]).supporters[voter]
EC.Storage.commit = function(path, lines, ...)
    if path == R.FILE and lines[1]:find('"op":"snapshot"', 1, true) then return false end
    return realCommit(path, lines, ...)
end
local saved = toggle()
EC.Storage.commit = realCommit
check(not saved and #files[R.FILE].lines == 512 and R.latest(t.types[5]).supporters[voter] == was,
    "LX-19: a refused checkpoint keeps the original history and the current vote")
assert(toggle())
R.init()
check(#files[R.FILE].lines < 512 and R.latest(t.types[5]).supporters[voter] ~= was and R.latest(t.types[1]).status == "allowed"
    and EC.jsonEncode(R.receipt("allowpair")) == original, "LX-20: checkpoint keeps votes, closed cases and original batch receipts")

-- Restore from the checkpoint alone: an existing settings file could hide a lost review switch.
for i = #files[R.FILE].lines + 1, 511 do assert(toggle()) end
assert(R.configure("requireApproval", false, R.info().configRev, "lx-admin"))
assert(R.host("compact", false))
files[DIR .. "settings.json"] = nil
R.init()
check(#files[R.FILE].lines < 512 and R.direct() and settings().requireApproval == false,
    "LX-20b: a checkpoint restores direct listing and rebuilds the missing settings file with review off")
assert(R.configure("requireApproval", true, R.info().configRev, "lx-admin"))

local path = DIR .. "receipts/allowpair.json"
local marker = path .. ".pending.json"
local oldFile = files[path]
files[path], files[marker] = nil, { lines = { "previous-lines=0" }, opens = 0 }
local rev = R.revision()
E.init()
for i = 1, 5 do tick() end
check(read("receipts/allowpair") and EC.jsonEncode(read("receipts/allowpair")) == original and R.revision() == rev and EC.Storage.clear(path),
    "LX-22: recover a receipt interrupted after the marker, without executing the decision again")
files[path], files[marker] = { lines = { "unconfirmed" }, opens = 0 }, { lines = { "previous-lines=0" }, opens = 0 }
E.init()
for i = 1, 5 do tick() end
check(files[path].lines[1] == "unconfirmed" and not EC.Storage.clear(path) and R.revision() == rev,
    "LX-23: never replace a disputed receipt or clear its marker")
files[path], files[marker] = oldFile, nil

for i = 1, 65 do
    local id = "archive" .. tostring(i)
    local receiptOld = R.host(id, false)
    files[DIR .. "decisions/" .. id .. ".json"] = { lines = { "{}" }, opens = 0 }
    files[DIR .. "receipts/" .. id .. ".json"] = { lines = { EC.jsonEncode(receiptOld) }, opens = 0 }
end
files[DIR .. "decisions/broken.json"] = { lines = { "{" }, opens = 0 }
E.init()
local quick = order("zpriority", 5)
quick.action, quick.reason = "deny", "supply"
local quickReceipt = send(quick)
check(quickReceipt and quickReceipt.status == "applied" and R.latest(t.types[5]).status == "denied",
    "LX-24: after restart a fresh batch finishes in two polls despite 65 completed decisions and broken input")

-- this world turns review off with its host channel still open: neither may follow it into another world
assert(R.configure("requireApproval", false, R.info().configRev, "lx-admin"))
assert(R.direct() and R.info().external)
local currentFile = R.FILE
local savedHistory = files[currentFile]
files[currentFile] = nil
R.init()
check(R.locked() and not R.writing() and R.info().error == "read_failed", "LX-25: missing history is not a first installation or a whitelist lock")
files[currentFile] = savedHistory
R.init({ meta = { realmId = "realm-100", epoch = "100" } })
local born = settings()
check(R.FILE ~= currentFile and #R.cases() == 0 and not R.info().external and R.info().enabled == true
    and R.info().requireApproval == true and not R.direct() and not R.locked()
    and born and born.realm == R.realm and born.external == false and born.requireApproval == true and born.enabled == true,
    "LX-26: a new world starts with no cases, no grant and review on, whatever the last world's settings.json said; its predecessor remains intact")
R.init()
local back = settings()
check(R.FILE == currentFile and R.receipt("zpriority").status == "applied" and R.info().requireApproval == false
    and back and back.realm == R.realm and back.requireApproval == false,
    "LX-27: returning to an older realm restores its own history and switches")
assert(R.configure("requireApproval", true, R.info().configRev, "lx-admin"))

assert(t.apply(t.players.fay, t.types[6]).ok)
local function interruptedBefore(id)
    local allowTypes = Codec.allowTypes
    Codec.allowTypes = function() return false, "file_write_failed", true end
    local r = R.host(id, order(id, 6))
    Codec.allowTypes = allowTypes
    assert(not r and R.writing())
end
interruptedBefore("unwritten")
R.init()
check(not R.locked() and R.receipt("unwritten").status == "conflict" and not Codec.typeAllowed(t.types[6]) and pending(6),
    "LX-28: never reapply a prepared write that did not land")
interruptedBefore("third")
local wl = files[Codec.FILE]
wl.lines[1] = wl.lines[1] .. " "
assert(Codec.load())
R.init()
check(not R.locked() and R.receipt("third").status == "conflict" and pending(6) and R.receipt("third").cases == nil,
    "LX-29: a different whitelist does not leave editing locked or attest to a decision")
tick()
check(read("requests").ruleRev == Codec.ruleRev(), "LX-30: a changed whitelist revision is exported on the next poll")
interruptedBefore("independent")
assert(Codec.allowTypes({ t.types[6] }, Codec.ruleRev(), "operator"))
files[Codec.FILE].lines[1] = "{  "
assert(Codec.load())
R.init()
R.info(true)
check(not R.writing() and R.receipt("independent").status == "conflict" and R.latest(t.types[6]).source == "rules"
    and R.latest(t.types[6]).status == "allowed", "LX-31: an independent opening settles the case without crediting the interrupted batch")
