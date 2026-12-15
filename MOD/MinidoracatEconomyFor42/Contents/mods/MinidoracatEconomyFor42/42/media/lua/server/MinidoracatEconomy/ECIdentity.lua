-- MinidoracatEconomyFor42 - login names, legacy wallet routes and reservations.
if not MinidoracatEconomy or not MinidoracatEconomy.Admin then
    require "MinidoracatEconomy/ECAdmin"
end
local EC = MinidoracatEconomy
local S = EC and EC.Server
local L = EC and EC.Ledger
local X = EC and EC.Export
local A = EC and EC.Admin
if not S or not S.AUTHORITY or not L or not X or not A then
    return
end

EC.Identity = EC.Identity or {}
local Id = EC.Identity

Id.FILE = "MinidoracatEconomy/identity/bindings.json"
local LIMIT, PAGE = 100000, 50
local wide = pcall(string.char, 12288)
local ideographicSpace = wide and string.char(12288) or "\227\128\128"
local root, loaded, lineCount
local reserved, disabled, uncertain, routes = {}, {}, {}, {}
local names, notified = {}, {}

local function valid(name)
    return type(name) == "string" and #name <= 64 and not string.find(name, "%c")
        and string.find(string.gsub(name, ideographicSpace, ""), "%S") ~= nil and not L.isSystemAccount(name)
end

-- Only the last, completed marker in the world is authoritative. Neither the private
-- journal nor an event from another save can establish a new wallet route.
local function loadRoutes(md)
    if md.identity == nil then md.identity = {} end
    local state = md.identity
    if type(state) ~= "table" then return false end
    if state.merged == nil then state.merged = {} end
    local merged = state.merged
    if type(merged) ~= "table" then return false end
    local ids = {}
    for alias, rec in pairs(merged) do
        if valid(alias) then
            local into = type(rec) == "table" and rec.into
            local ok = valid(into) and merged[into] == nil and type(rec.epoch) == "string"
                and string.find(rec.epoch, "^%d+$") and type(rec.seq) == "number" and rec.seq > 0
                and rec.seq == math.floor(rec.seq) and rec.seq <= md.meta.seq
                and rec.mergeId == EC.makeId(rec.epoch, rec.seq) and type(rec.at) == "number"
                and rec.at > 0 and rec.at < math.huge
            local wallets = md.wallets and md.wallets[alias]
            if ok and wallets ~= nil then
                if type(wallets) ~= "table" then ok = false else
                    for _, w in pairs(wallets) do
                        if type(w) ~= "table" or w.available ~= 0 or (w.reserved or 0) ~= 0 then ok = false end
                    end
                end
            end
            if ok then
                local other = ids[rec.mergeId]
                if other then uncertain[other], ok = true, false else ids[rec.mergeId] = alias end
            end
            if ok then routes[alias] = into else uncertain[alias] = true end
        end
    end
    return true
end

-- Only reservation transitions matter. A malformed bind cannot release a reservation.
-- The other historical rows are inert, not evidence of ownership.
local function replay(row)
    if type(row) ~= "table" then return false end
    local name, k = row.name, row.k
    if row.v == 1 then
        if k == "import" or k == "primary" or k == "canon" or k == "conflict" or k == "transfer" then return true end
        if valid(name) then
            if k == "reserve" then reserved[name] = true; return true end
            if k == "bind" and (row.ticket ~= nil or row.src == "TRANSFER") then return true end
            if k == "bind" and type(row.sid) == "string" and #row.sid <= 19 and string.find(row.sid, "^%d+$")
                and tonumber(row.sid) > 0 then
                reserved[name] = nil
                return true
            end
            local confirmed = valid(row.by) and type(row.at) == "number" and row.at > 0
                and row.at < math.huge and row.at == math.floor(row.at) and not A.reasonError(row.reason)
            if confirmed and k == "release" and reserved[name] then reserved[name] = nil; return true end
            if confirmed and k == "disable" and routes[name] and routes[name] == row.into
                and root.identity.merged[name].mergeId == row.mergeId then disabled[name] = true; return true end
        end
    end
    if not valid(name) then return false end
    uncertain[name] = true
    return true
end

function Id.load()
    loaded = false
    reserved, disabled, uncertain, routes = {}, {}, {}, {}
    if not root or not loadRoutes(root) or not EC.Storage.clear(Id.FILE) then return end
    local rows = EC.Storage.read(Id.FILE, LIMIT)
    if not rows or (#rows == 0 and (root.identity.hasJournal or EC.Storage.exists(Id.FILE) ~= false)) then return end
    for _, line in ipairs(rows) do
        if not replay(EC.jsonDecode(line)) then return end
    end
    if #rows > 0 then root.identity.hasJournal = true end
    for alias, into in pairs(routes) do
        if uncertain[alias] or uncertain[into] then
            uncertain[alias], routes[alias] = true, nil
        end
    end
    lineCount, loaded = #rows, true
end

function Id.init(md)
    root, names, notified = md or S.modData(), {}, {}
    Id.load()
    if not loaded then EC.log("Login records unreadable; check the private journal and world before restarting") end
end

function Id.route(name)
    return routes[name]
end

-- Historical settlement and save evidence keep the original route, even after revocation.
function Id.settlementReady(name)
    return loaded and root == S.modData() and valid(name) and not uncertain[name]
end

function Id.account(name)
    if not Id.settlementReady(name) or disabled[name] or reserved[name] or reserved[routes[name]] then return nil end
    return routes[name] or name
end

-- Pin only the player object. A new occupant of the same seat starts independently.
function Id.seatName(player)
    if not player or not instanceof(player, "IsoPlayer") or instanceof(player, "IsoAnimal") or player:getPlayerNum() ~= 0 then return nil end
    local name = player:getUsername()
    if names[player] == nil then names[player] = valid(name) and name or false end
    if names[player] ~= name then names[player] = false; return nil end
    if names[player] then return name end
end

function Id.prune(online)
    for p in pairs(names) do
        if not online[p] then names[p], notified[p] = nil, nil end
    end
end

function S.login(player)
    local name = Id.seatName(player)
    if name and Id.account(name) then return name end
end

function S.principal(player)
    return Id.account(Id.seatName(player))
end

function Id.refuse(player)
    if not player or not instanceof(player, "IsoPlayer") or instanceof(player, "IsoAnimal") or player:getPlayerNum() ~= 0 then return end
    local ms = EC.now()
    if notified[player] and ms - notified[player] < 60000 then return end
    notified[player] = ms
    local args = {}
    if S.Rewards then S.Rewards.stamp(args) end
    S.reply(player, "identity.unverified", args)
end

local function statusOf(name)
    if uncertain[name] then return "review" end
    if reserved[name] then return "reserved" end
    if disabled[name] then return "disabled" end
    if routes[name] then return "shared" end
end

function Id.status()
    return { unreadable = not loaded, review = EC.countKeys(uncertain) }
end

local function list(args)
    if not loaded then return { ok = false, error = "not_ready" } end
    local query, page = args.query or "", args.page or 1
    if type(query) ~= "string" or #query > 64 or string.find(query, "%c") or type(page) ~= "number"
        or page < 1 or page ~= math.floor(page) then return { ok = false, error = "invalid_args" } end
    local needle, keys, seen = string.lower(query), {}, {}
    for _, set in ipairs({ routes, reserved, uncertain }) do
        for name in pairs(set) do
            if not seen[name] and valid(name) and (string.find(string.lower(name), needle, 1, true)
                or (routes[name] and string.find(string.lower(routes[name]), needle, 1, true))) then
                seen[name] = true
                keys[#keys + 1] = name
            end
        end
    end
    EC.sortSafe(keys, function(a, b) return a < b end)
    local pages, items = math.max(1, math.ceil(#keys / PAGE)), {}
    page = math.min(page, pages)
    for i = (page - 1) * PAGE + 1, math.min(#keys, page * PAGE) do
        local name = keys[i]
        items[#items + 1] = { name = name, account = routes[name], state = statusOf(name) }
    end
    return { ok = true, items = items, page = page, pages = pages, total = #keys }
end

local function change(player, args)
    local name, action = args.name, args.action
    local err, reason = A.reasonError(args.reason)
    if err then return { ok = false, error = err } end
    if not loaded then return { ok = false, error = "not_ready" } end
    if name == S.login(player) then return { ok = false, error = "self_target" } end
    if not valid(name) or args.confirm ~= name or args.account ~= routes[name]
        or statusOf(name) ~= (action == "disable" and "shared" or "reserved") then
        return { ok = false, error = "invalid_args" }
    end
    local row = { v = 1, k = action, name = name, at = EC.now(), by = S.login(player), reason = reason }
    if action == "disable" then row.into, row.mergeId = routes[name], root.identity.merged[name].mergeId end
    if not EC.Storage.commit(Id.FILE, { EC.jsonEncode(row) }, LIMIT, true, lineCount) then
        loaded = false
        return { ok = false, error = "write_failed" }
    end
    lineCount, root.identity.hasJournal = lineCount + 1, true
    local before = statusOf(name)
    replay(row)
    X.audit({ admin = row.by, target = name, action = action == "disable" and "ALIAS_DISABLE" or "NAME_RELEASE",
        reason = reason, field = "identity" }, { oldState = before, account = routes[name] })
    if S.Entitlements then S.Entitlements.invalidateQuotes(name) end
    if S.Wallet then S.Wallet.invalidateSession(name) end
    local players = S.seats()
    for i = 0, (players and players:size() or 0) - 1 do
        local p = players:get(i)
        local login = Id.seatName(p)
        if login == name or (action == "release" and routes[login] == name) then
            notified[p] = nil
            if S.principal(p) then S.refreshIdentity(p, login) else Id.refuse(p) end
        end
    end
    return { ok = true }
end

S.handlers["admin.identity"] = function(player, args)
    args = type(args) == "table" and args or {}
    local action = args.action
    local requestId = type(args.requestId) == "string" and args.requestId ~= "" and #args.requestId <= A.REQUEST_ID_MAX
        and not string.find(args.requestId, "%c") and args.requestId or nil
    local write = action == "disable" or action == "release"
    if not A.gate(player, "admin.identity", write, requestId) then return end
    local res
    if action == "status" then res = list(args)
    elseif write and requestId then res = change(player, args)
    else res = { ok = false, error = "invalid_args" } end
    res.requestId, res.status = requestId, Id.status()
    res.perms = { read = true, write = A.isAdmin(player) }
    S.reply(player, "admin.identity", res)
end

S.Identity = Id
S.onInit(Id.init)
return Id
