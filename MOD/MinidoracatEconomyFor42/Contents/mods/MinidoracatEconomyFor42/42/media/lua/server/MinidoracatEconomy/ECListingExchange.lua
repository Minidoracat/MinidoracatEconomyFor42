-- This directory only exchanges listing requests. The private journal is never exported.
if not MinidoracatEconomy or not MinidoracatEconomy.ListingRequests then
    require "MinidoracatEconomy/ECListingRequests"
end
local EC = MinidoracatEconomy
local S, R, F = EC.Server, EC.ListingRequests, EC.Storage
if not S or not S.AUTHORITY or not R then return end

local DIR = EC.Export.ROOT .. "/listing"
local IN = DIR .. "/decisions"
local OUT = DIR .. "/receipts"
local E = { DIR = DIR }
EC.ListingExchange = E
local lastPoll, lastExport, exported, ruleRev, delivered, cursor
local settling
local reserved = { con = true, prn = true, aux = true, nul = true }
local fields = { schema = true, realm = true, epoch = true, ruleRev = true, batchId = true,
    expiresAt = true, action = true, reason = true, cases = true }

local function snapshot(info, now)
    local rows = {}
    local start = now - 30 * 86400000
    for _, c in ipairs(R.cases()) do
        if c.status == "pending" or c.closedAt >= start then
            rows[#rows + 1] = { id = c.id, rev = c.rev, fullType = c.fullType, status = c.status,
                supporters = EC.countKeys(c.supporters), requestedAt = c.requestedAt,
                closedAt = c.closedAt, retryAt = c.retryAt, reason = c.reason }
        end
    end
    local doc = { schema = 1, realm = R.realm, epoch = R.epoch, generatedAt = now, ruleRev = info.ruleRev,
        enabled = info.enabled, external = info.external, count = #rows, cases = rows }
    return F.write(DIR .. "/requests.json", { EC.jsonEncode(doc) })
end

local function export(now, info)
    if info.error then return end
    if exported == R.revision() and ruleRev == info.ruleRev and now >= lastExport and now - lastExport < 30000 then return end
    -- The heartbeat is published last, so a torn export cannot advertise a fresh snapshot.
    if not snapshot(info, now) or not F.write(DIR .. "/live.json", { EC.jsonEncode({ schema = 1, realm = R.realm,
        epoch = R.epoch, at = now }) }) then
        EC.log("listing summary write failed")
        return
    end
    lastExport, exported, ruleRev = now, R.revision(), info.ruleRev
end

local function parse(line, id)
    if #line > 16384 then return nil end
    -- The tool emits sorted, compact JSON. Comparing the original also rejects duplicate fields.
    local depth, quoted, escaped = 0, false, false
    for i = 1, #line do
        local ch = string.sub(line, i, i)
        if escaped then escaped = false
        elseif quoted and ch == "\\" then escaped = true
        elseif ch == '"' then quoted = not quoted
        elseif not quoted then
            if ch == "[" or ch == "{" then depth = depth + 1 end
            if ch == "]" or ch == "}" then depth = depth - 1 end
            if depth > 4 or depth < 0 then return nil end
        end
    end
    local d = EC.jsonDecode(line)
    if type(d) ~= "table" or d.batchId ~= id then return nil end
    if d.schema ~= 1 or type(d.realm) ~= "string" or type(d.epoch) ~= "string"
        or type(d.ruleRev) ~= "string" or type(d.expiresAt) ~= "number"
        or d.expiresAt ~= math.floor(d.expiresAt) or not R.checkBatch(d.cases, d.action, d.reason) then return false end
    for key in pairs(d) do if not fields[key] then return false end end
    if EC.jsonEncode(d) ~= line then return false end
    return d
end

-- Batches are immutable. Preserve any disputed receipt and report it once per boot.
local function hold(id, reason)
    EC.log("listing batch " .. id .. ": " .. reason .. "; check the original batch before restarting")
    delivered[id] = true
end

local function process(id, prior)
    local path = OUT .. "/" .. id .. ".json"
    local result = R.receipt(id)
    local present = F.exists(path)
    if present == nil then return end
    local marker = path .. ".pending.json"
    if not F.clear(path) then
        local pending = F.read(marker, 1)
        if not result or not pending or pending[1] ~= "previous-lines=0" then return hold(id, "uncertain receipt") end
        -- Resume only the projection of an already durable result, never the decision itself.
        local line = EC.jsonEncode(result)
        if present then
            local old = F.read(path, 1)
            if not old or old[1] ~= line then return hold(id, "interrupted receipt differs") end
        elseif not F.write(path, { line }) then return hold(id, "receipt recovery failed") end
        if not F.write(marker, {}) then return hold(id, "receipt marker not cleared") end
        delivered[id] = true
        return
    end
    if present then
        local old = F.read(path, 1)
        if not result or not old or old[1] ~= EC.jsonEncode(result) then return hold(id, "receipt mismatch") end
        delivered[id] = true
        return
    end
    if not result then
        local lines = F.read(IN .. "/" .. id .. ".json", 1)
        if not lines or not lines[1] or #lines[1] > 16384 then return hold(id, "unreadable decision") end
        if not prior then settling[id] = lines[1]; return end
        if lines[1] ~= prior then return hold(id, "decision changed") end
        local decision = parse(prior, id)
        if decision == nil then return hold(id, "invalid decision") end
        result = R.host(id, decision)
    end
    if not result then return end
    if not F.commit(path, { EC.jsonEncode(result) }, 1, false, 0) then
        EC.log("listing receipt not confirmed for " .. id .. "; retaining the recorded decision")
        return
    end
    delivered[id] = true
end

-- Between two decisions Economy may stop: what is not begun waits for the next start.
local function poll()
    if EC.countKeys(settling) > 0 then
        local previous = settling
        settling = {}
        for id, line in pairs(previous) do
            if not S.nextWork() then return end
            process(id, line)
        end
        return
    end
    local ok, list = pcall(listFilesInZomboidLuaDirectory, IN)
    if not ok or not list then EC.log("cannot list pending listing decisions"); return end
    local n = list:size()
    -- Old receipt repairs have a separate allowance so a restart cannot starve fresh decisions.
    local repairs, fresh = 0, 0
    for i = 1, n do
        local name = tostring(list:get(cursor % n))
        cursor = (cursor + 1) % n
        local id = string.match(name, "^([a-z0-9_%-]+)%.json$")
        if id and #id <= 48 and not delivered[id] and not reserved[id]
            and not string.match(id, "^com%d$") and not string.match(id, "^lpt%d$") then
            local old = R.receipt(id) ~= nil
            if not old or repairs < 4 then
                if not S.nextWork() then return end
                process(id, nil)
                if old then repairs = repairs + 1 else fresh = fresh + 1 end
                if fresh >= 8 then return end
            end
        end
    end
end

function E.init()
    lastPoll, lastExport, exported, ruleRev, delivered, cursor = 0, 0, nil, nil, {}, 0
    settling = {}
    if R.locked() then return end
    local marker = IN .. "/ready.txt"
    if F.exists(marker) == false and not F.write(marker, { "MinidoracatEconomy" }) then
        EC.log("cannot prepare listing decision directory")
    end
    export(EC.now(), R.info(true))
end

function E.tick()
    local now = EC.now()
    if now >= lastPoll and now - lastPoll < 2000 then return end
    lastPoll = now
    if R.locked() and R.info(true).error then return end
    R.flushSeen()
    poll()
    if (exported ~= R.revision() or ruleRev ~= EC.Codec.currentRuleRev() or now < lastExport or now - lastExport >= 30000) and S.nextWork() then
        export(now, R.info(true))
    end
end
S.onInit(E.init)
S.addTick(E.tick)
return E
