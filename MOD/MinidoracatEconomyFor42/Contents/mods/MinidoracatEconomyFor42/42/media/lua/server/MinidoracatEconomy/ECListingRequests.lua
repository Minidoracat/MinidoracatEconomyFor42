-- Each realm keeps its own request history across rollbacks of the world save.
if not MinidoracatEconomy or not MinidoracatEconomy.Codec then
    require "MinidoracatEconomy/ECCodec"
end
local EC = MinidoracatEconomy
local S, Codec, X, F = EC.Server, EC.Codec, EC.Export, EC.Storage
if not S or not S.AUTHORITY or not Codec then return end

local R = {}
EC.ListingRequests = R
local WEEK = 7 * 86400000
local REASONS = { policy = true, supply = true, compatibility = true }
local history, cases, byId, latest, pending, batches, counts
local ready, intent, enabled, requireApproval, external, externalSince, revision
local SETTINGS, SETTINGS_LIMIT = X.ROOT .. "/listing/settings.json", 64
local settingsSeen, settingsError
local grant, world, seenChanges, lastRule, configRev, votesChanged
local WINDOW = 512
local function accountCounts(account)
    local n = counts[account]
    if not n then n = { owned = 0, supported = 0, unread = 0 }; counts[account] = n end
    return n
end

local function closeCase(c, status, e)
    pending[c.fullType] = nil
    c.status, c.source, c.closedAt, c.reason = status, e.source, e.at, e.reason
    c.rev = c.rev + 1
    c.batchId, c.reviewer = e.batchId, e.actor
    if status == "denied" then c.retryAt = e.at + WEEK end
    for name in pairs(c.supporters) do
        local n = counts[name]
        if name == c.owner then n.owned = n.owned - 1 else n.supported = n.supported - 1 end
        n.unread = n.unread + 1
    end
end

local function restore(e)
    if type(e.enabled) ~= "boolean" or (e.requireApproval ~= nil and type(e.requireApproval) ~= "boolean")
        or type(e.cases) ~= "table" or type(e.batches) ~= "table"
        or EC.countKeys(e.cases) ~= #e.cases or e.count ~= #e.cases then return false end
    enabled, grant, externalSince, batches = e.enabled, e.grant, e.externalSince, e.batches
    requireApproval, external = e.requireApproval ~= false, grant ~= nil
    for _, c in ipairs(e.cases) do
        if byId[c.id] or pending[c.fullType] or not c.supporters[c.owner] or type(c.seen) ~= "table" then return false end
        cases[#cases + 1], byId[c.id], latest[c.fullType] = c, c, c
        if c.status == "pending" then pending[c.fullType] = c end
        for account in pairs(c.supporters) do
            local n = accountCounts(account)
            if c.status == "pending" then
                if account == c.owner then n.owned = n.owned + 1 else n.supported = n.supported + 1 end
            elseif not c.seen[account] then n.unread = n.unread + 1 end
        end
    end
    return true
end

local function markSeen(c, account)
    if not c.seen[account] then
        c.seen[account] = true
        local n = accountCounts(account)
        n.unread = n.unread - 1
    end
end

-- A prepare is not a result. Only the matching finish can close its cases.
local function apply(e)
    local op = e.op
    if intent and op ~= "finish" then return false end
    if op == "config" then
        if type(e.enabled) ~= "boolean" or type(e.external) ~= "boolean"
            or (e.requireApproval ~= nil and type(e.requireApproval) ~= "boolean") then return false end
        if external ~= e.external or grant ~= e.grant then externalSince = e.at end
        requireApproval = e.requireApproval ~= false
        enabled, external, grant = e.enabled, e.external, e.grant
        configRev = R.epoch .. ":" .. tostring(e.n)
    elseif op == "create" then
        if byId[e.id] or pending[e.fullType] or not e.category or not e.account then return false end
        local c = { id = e.id, rev = 1, fullType = e.fullType, category = e.category, status = "pending",
            requestedAt = e.at, owner = e.account, supporters = { [e.account] = true }, seen = {} }
        cases[#cases + 1], byId[c.id], latest[c.fullType], pending[c.fullType] = c, c, c, c
        local n = accountCounts(e.account)
        n.owned = n.owned + 1
    elseif op == "support" or op == "undo" then
        local c = byId[e.id]
        if not c or c.status ~= "pending" or c.owner == e.account or (c.supporters[e.account] == true) ~= (op == "undo") then return false end
        local n = accountCounts(e.account)
        n.supported = n.supported + (op == "support" and 1 or -1)
        c.supporters[e.account] = op == "support" or nil
    elseif op == "seen" then
        for _, row in ipairs(e.rows) do
            local c = byId[row.id]
            if not c or c.status == "pending" or not c.supporters[row.account] then return false end
            markSeen(c, row.account)
        end
    elseif op == "rules" then
        for _, row in ipairs(e.rows) do
            local c = byId[row.id]
            if not c or c.status ~= "pending" then return false end
            closeCase(c, row.status, e)
            if row.status == "blocked" then c.reason = "blocked" end
        end
    elseif op == "prepare" then
        if not e.before or not e.after or e.before == e.after then return false end
        intent = e
    elseif op == "finish" or op == "deny" or op == "reject" then
        local d = e
        if op == "finish" then
            if not intent or e.ref ~= intent.n then return false end
            d = intent
        end
        if e.result == "applied" then
            if op == "reject" then return false end
            for _, row in ipairs(d.cases) do
                local c = byId[row.id]
                if not c or c.status ~= "pending" or c.rev ~= row.rev or c.fullType ~= row.fullType then return false end
            end
            for _, row in ipairs(d.cases) do
                closeCase(byId[row.id], op == "deny" and "denied" or "allowed", d)
            end
        end
        if d.source == "host" then
            if batches[d.batchId] then return false end
            local receipt = { schema = 1, realm = R.realm, epoch = d.epoch, batchId = d.batchId, at = e.at, status = e.result }
            if e.result == "applied" then receipt.action, receipt.reason, receipt.cases = d.action, d.reason, d.cases end
            batches[d.batchId] = receipt
        end
        if op == "finish" then intent = nil end
    else
        return false
    end
    return true
end

local function stop()
    ready = false
    EC.log("listing requests paused; check private history, pending writes and whitelist")
    return false, "file_write_failed"
end

local function commit(line, append)
    if F.commit(R.FILE, { line }, WINDOW + 1, append, history) then return true end
    if not F.clear(R.FILE) then return stop() end
    return false, "file_write_failed"
end

-- Keep the verified append prefix bounded without discarding cases or host outcomes.
local function record(e)
    if not ready then return false, "read_failed" end
    if #history >= WINDOW and not intent then
        local checkpoint = EC.jsonEncode({ op = "snapshot", schema = 1, realm = R.realm, n = revision, at = EC.now(),
            enabled = enabled, requireApproval = requireApproval, grant = grant, externalSince = externalSince,
            count = #cases, cases = cases, batches = batches })
        local ok, err = commit(checkpoint, false)
        if not ok then return false, err end
        history = { checkpoint }
    end
    e.n, e.realm, e.at, e.schema = revision + 1, R.realm, e.at or EC.now(), 1
    local line = EC.jsonEncode(e)
    local ok, err = commit(line, true)
    if not ok then return false, err end
    history[#history + 1] = line
    if not apply(e) then return stop() end
    world.listingHistory = true
    revision = e.n
    return true
end

local function changed(...)
    local approved = ...
    votesChanged = false
    S.broadcast("listing.changed", approved and { approved = true } or {})
    return true
end

local function announce(d)
    if d.action == "allow" then S.broadcast("market.whitelist", { at = EC.now() }) end
    X.audit({ action = "whitelist", field = d.action, target = d.batchId, admin = d.actor, ok = true,
        count = #d.cases, source = d.source, reason = d.reason })
    return changed(d.action == "allow")
end

-- A lost acknowledgement can only bring back a notification, never a vote or a decision.
function R.flushSeen()
    if votesChanged then changed() end
    if ready and not intent and #seenChanges > 0 and record({ op = "seen", rows = seenChanges }) then
        seenChanges = {}
    end
end

local function finish(refused)
    local hash = Codec.ruleRev()
    if not refused and not hash then return false, "read_failed" end
    local d = intent
    local absent = 0
    for _, row in ipairs(d.cases) do
        if not Codec.explicitlyAllowed(row.fullType) then absent = absent + 1 end
    end
    local applied = not refused and hash == d.after and absent == 0
    local ok, err = record({ op = "finish", ref = d.n, result = applied and "applied" or "conflict" })
    if not ok then return false, err end
    if not applied then
        EC.log("listing decision " .. d.batchId .. " not confirmed: before=" .. d.before .. " after=" .. d.after
            .. " current=" .. tostring(hash) .. " absent=" .. tostring(absent) .. "; reconciling against current rules")
        return false, "whitelist_stale"
    end
    return announce(d)
end

local function hostEnabled()
    return external and grant ~= nil and grant == world.listingGrant
end

function R.direct()
    return ready and not intent and requireApproval == false
end

local function currentSettings()
    return { realm = R.realm, enabled = enabled, requireApproval = requireApproval, external = hostEnabled() }
end

local function parseSettings(text)
    if #text > 2048 or string.find(text, "[%[%]]") then return nil end
    -- Four required scalar fields: count separators too, since jsonDecode keeps the last duplicate.
    local _, fields = string.gsub(text, ":", "")
    if fields ~= 4 then return nil end
    local d = EC.jsonDecode(text)
    if type(d) == "table" and type(d.realm) == "string" and string.match(d.realm, "^realm%-%d+$")
        and type(d.enabled) == "boolean" and type(d.requireApproval) == "boolean" and type(d.external) == "boolean" then
        return d
    end
end

local function settingsText()
    if not F.clear(SETTINGS) then return nil end
    local lines = F.read(SETTINGS, SETTINGS_LIMIT)
    if not lines then return nil end
    if #lines == 0 and F.exists(SETTINGS) == false then return nil, lines end
    return table.concat(lines, "\n"), lines
end

local function settingsState(text, failed, notify)
    local changedState = settingsError ~= failed
    settingsSeen, settingsError = text, failed
    if failed and changedState then EC.log("listing settings not applied; check " .. SETTINGS) end
    if changedState or notify then S.broadcast("listing.changed", { settings = true }) end
end

local function auditSetting(field, before, after, actor)
    if before ~= after then
        X.audit({ action = "whitelist", field = "requests", target = field, admin = actor,
            before = before and "on" or "off", after = after and "on" or "off", ok = true })
    end
end

-- Both the watcher and the desk accept the same complete settings, never a partial update.
local function acceptSettings(d, text, actor)
    local old = currentSettings()
    local refresh = old.enabled ~= d.enabled or old.requireApproval ~= d.requireApproval
    local update = refresh or external ~= d.external or old.external ~= d.external
    if update then
        local token = d.external and (old.external and grant or (R.epoch .. ":" .. tostring(revision + 1))) or nil
        local ok, err = record({ op = "config", enabled = d.enabled, requireApproval = d.requireApproval,
            external = d.external, grant = token, actor = actor })
        if not ok then return false, err end
        if d.external and not old.external then world.listingGrant = token end
        auditSetting("enabled", old.enabled, d.enabled, actor)
        auditSetting("requireApproval", old.requireApproval, d.requireApproval, actor)
        auditSetting("external", old.external, d.external, actor)
    end
    if not d.external then world.listingGrant = nil end
    world.listingRefused = nil
    if refresh then
        S.broadcast("market.whitelist", { at = EC.now(), enabled = enabled, requireApproval = requireApproval,
            error = not Codec.currentRuleRev() and "read_failed" or nil })
    end
    settingsState(text, false, update)
    return true
end

local function writeSettings(d, lines, actor)
    local text = EC.jsonEncode(d)
    if not F.commit(SETTINGS, { text }, SETTINGS_LIMIT, false, lines) then
        if not F.clear(SETTINGS) or not actor then settingsState(nil, true, false) end
        return false, "file_write_failed"
    end
    local ok, err = acceptSettings(d, text, actor or "settings.json")
    if not ok and not actor then
        -- The automatic repair only closes a stale grant. Retry the journal, not the file write.
        settingsState(nil, true, false)
    elseif not ok then
        -- Never treat a refused desk change as a hand edit on the next poll.
        if not F.commit(SETTINGS, lines, SETTINGS_LIMIT, false, { text }) then
            -- for loadSettings: the file says it and nobody accepted it; `was` is what held then
            world.listingRefused = { text = text, was = EC.jsonEncode(currentSettings()), n = revision }
            EC.log("listing settings rollback unconfirmed; check " .. SETTINGS)
            if F.clear(SETTINGS) then
                -- Failed before storage could leave its backup: keep the old values for restart recovery.
                table.insert(lines, 1, "previous-lines=" .. tostring(#lines))
                if not F.write(SETTINGS .. ".pending.json", lines) then
                    EC.log("listing settings not protected; restore the file before restarting")
                end
            end
            settingsState(text, true, false)
        elseif #lines == 0 then
            settingsState("", true, false)
        end
    end
    return ok, err
end

local function loadSettings(boot, expected)
    if not ready or intent then return end
    local text, lines = settingsText()
    if not lines then settingsState(nil, true, false); return end
    if not boot and expected ~= text then return end
    local d, refused = text and parseSettings(text), world.listingRefused
    if boot and (not text or (d and d.realm ~= R.realm)) then
        writeSettings(currentSettings(), lines, nil)
    elseif not d or d.realm ~= R.realm then
        settingsState(text, true, false)
    elseif refused and text == refused.text and revision <= refused.n + 1 then
        -- One row more than then can be the refused change itself, on the disk after all. More: an earlier
        -- release, which does not know of the refusal, has long taken it in.
        local was = parseSettings(refused.was)
        was.external = was.external and hostEnabled()
        if writeSettings(was, lines, nil) then EC.log("listing settings put back: " .. SETTINGS .. " still held a refused change") end
    elseif d.external and (grant ~= world.listingGrant or (external and not hostEnabled())) then
        -- A rollback of either store cannot turn an unchanged external=true into a new grant.
        d.external = false
        writeSettings(d, lines, nil)
    elseif not acceptSettings(d, text, "settings.json") then
        settingsState(nil, true, false)
    end
end

S.watchFile(SETTINGS, function()
    local text, lines = settingsText()
    if not lines and ready and not settingsError then settingsState(nil, true, false) end
    return text
end, function()
    -- a refused change still in the file is looked at every time, until the disk lets loadSettings put it back
    return not world.listingRefused and settingsSeen or nil
end, function(text)
    loadSettings(false, text)
end)

function R.init(root)
    world, grant, seenChanges, lastRule = root or S.modData(), nil, {}, nil
    local meta = world.meta
    R.realm, R.epoch = meta.realmId, meta.epoch .. "-" .. tostring(S.startIndex)
    ready, intent, enabled, requireApproval, external, externalSince, revision = false, nil, true, true, false, 0, 0
    settingsSeen, settingsError = nil, false
    cases, byId, latest, pending, batches, counts = {}, {}, {}, {}, {}, {}
    configRev, votesChanged = R.epoch .. ":0", false
    if not string.match(R.realm, "^realm%-%d+$") then return stop() end
    R.FILE = X.ROOT .. "/listing-private-" .. R.realm .. ".json"
    if not F.clear(R.FILE) then return stop() end
    history = F.read(R.FILE, WINDOW + 1)
    if not history then return stop() end
    if #history == 0 and (world.listingHistory or world.listingGrant or F.exists(R.FILE) ~= false) then
        EC.log("missing listing history; restore " .. R.FILE)
        return stop()
    end
    for i, line in ipairs(history) do
        local e = EC.jsonDecode(line)
        if type(e) ~= "table" or e.schema ~= 1 or e.realm ~= R.realm or type(e.at) ~= "number" then return stop() end
        if i == 1 and e.op == "snapshot" then
            if type(e.n) ~= "number" or not restore(e) then return stop() end
        elseif e.n ~= revision + 1 or not apply(e) then return stop() end
        revision = e.n
    end
    if #history > 0 then world.listingHistory = true end
    ready = true
    -- Never execute an old decision on startup. A changed file must already match the intended result.
    if intent then finish(false) end
    loadSettings(true, nil)
    return ready
end
S.onInit(R.init)

function R.locked() return not ready or intent ~= nil end
function R.writing() return ready and intent ~= nil end
function R.stats(account)
    local n = counts and counts[account]
    if not n then return 0, 0, 0 end
    return n.owned, n.supported, n.unread
end
function R.cases() return cases end
function R.latest(fullType) return latest[fullType] end
function R.receipt(batchId) return batches[batchId] end
function R.revision() return revision end

-- The file watcher, a category edit and a mod registration can all settle a pending case.
local function reconcile()
    local rows
    for fullType, c in pairs(pending) do
        local ok, _, why = Codec.requestableType(fullType)
        if not ok and why ~= "unknown" then
            rows = rows or {}
            rows[#rows + 1] = { id = c.id, status = why == "allowed" and "allowed" or "blocked" }
        end
    end
    if rows then
        if not record({ op = "rules", source = "rules", rows = rows }) then return false end
        changed()
    end
    local now = EC.now()
    for fullType, c in pairs(latest) do
        if c.retryAt then
            c.openNow = nil
            if c.retryAt > now then
                local _, _, why = Codec.requestableType(fullType)
                c.openNow = why == "allowed" or nil
            end
        end
    end
    return true
end

function R.info(...)
    local refresh = ...
    if ready and intent and refresh then finish(false) end
    -- Only decisions and writes verify disk; the existing file watcher owns reload timing.
    local rev = not R.locked() and Codec.currentRuleRev()
    if not rev or ((refresh or lastRule ~= rev) and not reconcile()) then
        return { enabled = false, requireApproval = true, external = false, error = "read_failed" }
    end
    lastRule = rev
    return { enabled = enabled, requireApproval = requireApproval, external = hostEnabled(), settingsError = settingsError,
        configRev = configRev, pending = EC.countKeys(pending), ruleRev = rev }
end

function R.configure(field, value, expected, actor)
    if (field ~= "enabled" and field ~= "external" and field ~= "requireApproval") or type(value) ~= "boolean" then
        return false, "invalid_args"
    end
    if R.locked() then return false, "read_failed" end
    if expected ~= configRev then return false, "case_stale" end
    local text, lines = settingsText()
    if not lines then return false, "file_write_failed" end
    if text and text ~= settingsSeen then return false, "case_stale" end
    local d = currentSettings()
    if d[field] == value and text and not settingsError then return true end
    d[field] = value
    return writeSettings(d, lines, actor)
end

function R.create(account, fullType, category)
    if R.locked() then return false, "read_failed" end
    if not enabled or not requireApproval then return false, "disabled" end
    local old = latest[fullType]
    if old and old.status == "pending" then return false, "already_pending" end
    if not Codec.ruleRev() then return false, "whitelist_stale" end
    local eligible, actual = Codec.requestableType(fullType)
    if not eligible or not actual or actual ~= category then return false, "not_eligible" end
    if old and old.retryAt and EC.now() < old.retryAt then return false, "cooldown" end
    if accountCounts(account).owned >= 5 then return false, "owner_limit" end
    local ok, err = record({ op = "create", account = account, id = "A" .. tostring(#cases + 1), fullType = fullType, category = category })
    if not ok then return false, err end
    return changed()
end

function R.participate(account, id, action)
    if R.locked() then return false, "read_failed" end
    local c = byId[id]
    if not c then return false, "case_stale" end
    if action == "seen" then
        if c.status == "pending" or not c.supporters[account] then return false, "not_eligible" end
        if c.seen[account] then return true end
        markSeen(c, account)
        seenChanges[#seenChanges + 1] = { id = id, account = account }
        return true
    elseif action == "support" or action == "undo" then
        if c.status ~= "pending" then return false, "case_stale" end
        if account == c.owner then return false, "not_eligible" end
        if action == "support" then
            if not enabled or not requireApproval then return false, "disabled" end
            if c.supporters[account] then return true end
            if accountCounts(account).supported >= 20 then return false, "support_limit" end
        elseif not c.supporters[account] then return false, "not_eligible" end
    else return false, "invalid_args" end
    local ok, err = record({ op = action, account = account, id = id })
    if ok then votesChanged = true end
    return ok, err
end

local function checkBatch(rows, action, reason)
    if action == "allow" then
        if reason ~= nil then return false end
    elseif action ~= "deny" or not REASONS[reason] then return false end
    if type(rows) ~= "table" or #rows < 1 or #rows > 20 or EC.countKeys(rows) ~= #rows then return false end
    local used = {}
    for i = 1, #rows do
        local r = rows[i]
        if type(r) ~= "table" or EC.countKeys(r) ~= 3 or type(r.id) ~= "string" or used[r.id]
            or type(r.rev) ~= "number" or type(r.fullType) ~= "string" then return false end
        used[r.id] = true
    end
    return true
end
R.checkBatch = checkBatch

local function decide(d)
    if not checkBatch(d.cases, d.action, d.reason) then return false, "invalid_args" end
    if R.locked() then return false, "read_failed" end
    if not d.before or Codec.ruleRev() ~= d.before then return false, "whitelist_stale" end
    local types = {}
    for i, row in ipairs(d.cases) do
        local c = byId[row.id]
        if not c or c.status ~= "pending" or c.fullType ~= row.fullType or c.rev ~= row.rev then return false, "case_stale" end
        local eligible, _, why = Codec.requestableType(c.fullType)
        -- An unreadable definition cannot be approved, but a reviewer can still release the slot.
        if not eligible and not (d.action == "deny" and why == "unknown") then return false, "case_stale" end
        types[i] = c.fullType
    end
    local ok, err
    if d.action == "allow" then
        d.after, err = Codec.allowHash(types, d.before)
        if not d.after or d.after == d.before then return false, err or "whitelist_stale" end
        d.op = "prepare"
        ok, err = record(d)
        if not ok then return false, err end
        local wrote, why, uncertain = Codec.allowTypes(types, d.before, d.actor)
        if not wrote and uncertain then return false, "file_write_failed" end
        ok, err = finish(not wrote)
        if not ok then return false, why or err end
        return true
    end
    d.op, d.result = "deny", "applied"
    ok, err = record(d)
    if not ok then return false, err end
    return announce(d)
end

function R.decide(rows, action, reason, rev, actor)
    return decide({ cases = rows, action = action, reason = reason, before = rev, actor = actor, source = "game",
        batchId = "G" .. tostring(revision + 1), epoch = R.epoch })
end

-- Only the server file reader calls this. Network commands cannot select this channel.
function R.host(batchId, order)
    if R.locked() then return nil end
    if batches[batchId] then return batches[batchId] end
    if not Codec.ruleRev() then return nil end
    local now, result = EC.now(), "invalid"
    if order then
        if order.realm ~= R.realm or order.epoch ~= R.epoch or order.expiresAt <= now or order.expiresAt > now + 120000 then
            result = "expired"
        elseif not hostEnabled() or order.expiresAt - 120000 < externalSince then
            result = "disabled"
        else
            local ok, err = decide({ cases = order.cases, action = order.action, reason = order.reason, before = order.ruleRev,
                source = "host", actor = "HOST_TOOL", batchId = batchId, epoch = R.epoch })
            if ok or R.locked() or batches[batchId] then return batches[batchId] end
            if err == "file_write_failed" or err == "read_failed" then return nil end
            result = "conflict"
        end
    end
    local epoch = R.epoch
    if order and order.realm == R.realm and #order.epoch <= 64 and string.match(order.epoch, "^%d+%-%d+$") then
        epoch = order.epoch
    end
    if not record({ op = "reject", source = "host", batchId = batchId, result = result, epoch = epoch }) then return nil end
    return batches[batchId]
end

return R
