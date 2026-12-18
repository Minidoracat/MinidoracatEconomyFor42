-- MinidoracatEconomyFor42 - listing requests: the player board and the admin review (server authority).
--
--   listing.requests {requestId, action = "list" | "create" | "support" | "undo" | "seen",   public
--                     tab, sort, page, query, types, category, fullType, itemId, id}
--   admin.requests   {requestId, action = "list" | "configure" | "allow" | "deny",            read /
--                     tab, sort, page, query, types, category, fullType,                     write
--                     field, value, configRev, cases = {{id, rev, fullType}, ...}, ruleRev, reason}
--
-- The cases live in ECListingRequests (R), which owns every core rule: one pending case per item
-- type, the per-account limits, the cooldown, the current whitelist. This file owns what R cannot
-- see: the gate, the shape of the packet, the terminal, a frozen account and the real item in the
-- backpack. Supporting needs no item. A public row names no account - only counts and the
-- viewer's own relation to the case; the host-side switch (`external`) and a case's `source` are
-- for administrators only. A refused gate answers with nothing but the refusal (A.gate).
--
-- R.info() reads the active rules. Writes still check the file.

if not MinidoracatEconomy or not MinidoracatEconomy.Admin then
    require "MinidoracatEconomy/ECAdmin"
end
if not MinidoracatEconomy or not MinidoracatEconomy.ListingRequests then
    require "MinidoracatEconomy/ECListingRequests"
end
local EC = MinidoracatEconomy
local S = EC and EC.Server
local A = EC and EC.Admin
local R = EC and EC.ListingRequests
local L = EC and EC.Ledger
local T = EC and EC.Terminal
local M = EC and EC.Mailbox
local Codec = EC and EC.Codec
if not S or not S.AUTHORITY or not A or not A.gate or not R or not L or not T or not M or not Codec then
    return
end

EC.ListingActions = EC.ListingActions or {}
local LA = EC.ListingActions

LA.PAGE = 20
LA.BATCH_MAX = 20
LA.QUERY_MAX = 64
LA.ID_MAX = 64
LA.TYPE_MAX = 128
LA.RULE_REV_MAX = 128
LA.REQUEST_ID_MAX = 96

local TABS = { pending = true, allowed = true, denied = true, mine = true, done = true }
local SORTS = { old = true, new = true, many = true }
local DENY_REASONS = { policy = true, supply = true, compatibility = true }
local PLAYER_ACTIONS = { list = true, create = true, support = true, undo = true, seen = true }
local ADMIN_ACTIONS = { list = true, configure = true, allow = true, deny = true }
-- The fields a request may carry: the list filters (kept on every action, so a write answers
-- with the page it was sent from) plus each write's own. A write carrying anything else is refused.
local LIST_KEYS = { requestId = true, action = true, tab = true, sort = true, page = true, query = true,
    types = true, category = true, fullType = true }
local ACTION_KEYS = {
    create = { itemId = true }, support = { id = true }, undo = { id = true }, seen = { id = true },
    configure = { field = true, value = true, configRev = true },
    allow = { cases = true, ruleRev = true, reason = true }, deny = { cases = true, ruleRev = true, reason = true },
}
local CASE_KEYS = 3   -- id, rev, fullType and nothing else

local function onlyKnown(args, own)
    for k in pairs(args) do
        if not LIST_KEYS[k] and not own[k] then return false end
    end
    return true
end

local function keyCount(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

local function str(v, max)
    return type(v) == "string" and v ~= "" and #v <= max and not string.find(v, "%c")
end

local function isInt(v, lo, hi)
    return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

local function supporterCount(c)
    local n = 0
    for _ in pairs(c.supporters or {}) do n = n + 1 end
    return n
end

local function relation(c, account)
    if c.owner == account then return "owner" end
    if c.supporters and c.supporters[account] then return "support" end
    return nil
end

-- A result the viewer still takes part in and has not opened yet. Withdrawn support is no
-- relation, so a case it left is never announced to it.
local function isUnread(c, mine, account)
    return mine ~= nil and c.status ~= "pending" and not (c.seen and c.seen[account])
end

function LA.publicRow(c, account, admin, supporters)
    local mine = relation(c, account)
    return {
        id = c.id, rev = c.rev, fullType = c.fullType, category = c.category, status = c.status,
        requestedAt = c.requestedAt, closedAt = c.closedAt, retryAt = c.retryAt, reason = c.reason,
        openNow = c.openNow, supporters = supporters or supporterCount(c), mine = mine,
        unread = isUnread(c, mine, account), source = admin and c.source or nil,
    }
end

-- The entry state a page needs, from the one R.info() of its reply: the switches, the pending
-- total, the rule revision and the viewer's own counts (R.stats: pending cases it raised /
-- supports, results it has not opened). `error` set or `enabled` false = the entry is hidden; an
-- unreadable file reports no counts at all.
function LA.summary(account, admin)
    local info = R.info() or {}
    local s = {
        enabled = info.enabled == true, requireApproval = info.requireApproval ~= false,
        pending = info.pending or 0, ruleRev = info.ruleRev, error = info.error,
        mineCount = 0, supportCount = 0, unread = 0,
    }
    if admin then
        s.external, s.configRev = info.external == true, info.configRev
        s.settingsError = info.settingsError == true
    end
    if s.error then
        s.pending = 0
    elseif account then
        local owned, supported, unread = R.stats(account)
        s.mineCount, s.supportCount, s.unread = owned or 0, supported or 0, unread or 0
    end
    return s
end

-- One backpack item for the market picker: true only for a real item the whitelist blocks that a
-- request could open; otherwise false and the codec's reason code.
function LA.requestable(item, cache)
    if R.direct() then return false, "disabled" end
    local ok, _, reason = Codec.requestableItem(item, cache)
    if ok then return true, nil end
    return false, reason or "not_eligible"
end

-- The newest case of an item type as a public row, or nil (R.latest is cached).
function LA.application(fullType, account)
    local c = R.latest(fullType)
    return c and LA.publicRow(c, account, false, nil) or nil
end

-- ---------- actions ----------

local function playerAct(player, account, args, action, requestId)
    if action == "create" then
        if not isInt(args.itemId, -2147483648, 2147483647) or not str(args.fullType, LA.TYPE_MAX) then
            return false, "invalid_args"
        end
        if not T.near(player) then return false, "not_at_terminal" end
        if L.isFrozen(account) then return false, "account_frozen" end
        local inv = player:getInventory()
        local item = inv and M.findTopLevel(inv, args.itemId)
        if not item or item:getFullType() ~= args.fullType then return false, "item_not_found" end
        local ok, category, reason = Codec.requestableItem(item, nil)
        if not ok then return false, reason or "not_eligible" end
        return R.create(account, args.fullType, category, requestId)
    end
    if not str(args.id, LA.ID_MAX) then return false, "invalid_args" end
    -- marking a result read is part of reading it; joining or leaving a case is a terminal act
    if action ~= "seen" then
        if not T.near(player) then return false, "not_at_terminal" end
        if action == "support" and L.isFrozen(account) then return false, "account_frozen" end
    end
    return R.participate(account, args.id, action, requestId)
end

-- {{id, rev, fullType}, ...}: exactly the keys 1..n (n = 1..BATCH_MAX), each a case with exactly
-- those three fields and an id of its own.
local function caseList(v)
    if type(v) ~= "table" then return nil end
    local n = keyCount(v)
    if n < 1 or n > LA.BATCH_MAX then return nil end
    local out, seen = {}, {}
    for i = 1, n do
        local c = v[i]
        if type(c) ~= "table" or keyCount(c) ~= CASE_KEYS or not str(c.id, LA.ID_MAX) or seen[c.id]
            or not isInt(c.rev, 1, 2147483647) or not str(c.fullType, LA.TYPE_MAX) then
            return nil
        end
        seen[c.id] = true
        out[i] = { id = c.id, rev = c.rev, fullType = c.fullType }
    end
    return out
end

local function adminAct(player, args, action, requestId)
    local actor = S.principal(player)
    if action == "configure" then
        if not str(args.configRev, LA.RULE_REV_MAX) then return false, "invalid_args" end
        return R.configure(args.field, args.value, args.configRev, actor)
    end
    local cases = caseList(args.cases)
    if not cases or not str(args.ruleRev, LA.RULE_REV_MAX) then return false, "invalid_args" end
    local reason = args.reason
    if action == "allow" and reason ~= nil then return false, "invalid_args" end
    if action == "deny" and not DENY_REASONS[reason] then return false, "invalid_args" end
    return R.decide(cases, action, reason, args.ruleRev, actor, requestId)
end

-- ---------- list ----------

local function inTab(c, tab, mine)
    local st = c.status
    if tab == "pending" then return st == "pending" end
    if tab == "allowed" then return st == "allowed" end
    if tab == "denied" then return st == "denied" or st == "blocked" end
    if tab == "done" then return st ~= "pending" end
    return mine ~= nil
end

-- Fills res with the tab counts (unfiltered), the page and, for an administrator, the categories
-- the cases carry (the filter's choices).
local function listInto(res, args, account, admin)
    if not admin and args.tab == "latest" then
        local c = str(args.fullType, LA.TYPE_MAX) and R.latest(args.fullType)
        res.items = c and { LA.publicRow(c, account, false, nil) } or {}
        res.page, res.pages, res.total = 1, 1, #res.items
        return
    end
    local tab = TABS[args.tab] and args.tab or "pending"
    local sort = SORTS[args.sort] and args.sort or "old"
    local page = isInt(args.page, 1, 100000) and args.page or 1
    local category = str(args.category, LA.TYPE_MAX) and args.category or nil
    local fullType = str(args.fullType, LA.TYPE_MAX) and args.fullType or nil
    local query = type(args.query) == "string"
        and string.lower(string.sub((string.gsub(args.query, "^%s*(.-)%s*$", "%1")), 1, LA.QUERY_MAX)) or ""
    if query == "" then query = nil end
    local types = query and EC.Market and EC.Market.typesOf(args.types) or nil
    local counts = { pending = 0, allowed = 0, denied = 0, mine = 0, done = 0 }
    local rows, cats = {}, {}
    for _, c in ipairs(R.cases() or {}) do
        local st, mine = c.status, relation(c, account)
        if st == "pending" then counts.pending = counts.pending + 1 else counts.done = counts.done + 1 end
        if st == "allowed" then counts.allowed = counts.allowed + 1
        elseif st == "denied" or st == "blocked" then counts.denied = counts.denied + 1 end
        if mine then counts.mine = counts.mine + 1 end
        if admin and c.category then cats[c.category] = true end
        if inTab(c, tab, mine) and (not category or c.category == category) and (not fullType or c.fullType == fullType)
            and (not query or (types and types[c.fullType])
                or string.find(string.lower(tostring(c.fullType)), query, 1, true)) then
            rows[#rows + 1] = c
        end
    end
    local n = {}
    for _, c in ipairs(rows) do n[c] = supporterCount(c) end
    EC.sortSafe(rows, function(a, b)
        if sort == "many" and n[a] ~= n[b] then return n[a] > n[b] end
        local at, bt = a.requestedAt or 0, b.requestedAt or 0
        if at ~= bt then
            if sort == "new" then return at > bt end
            return at < bt
        end
        return tostring(a.id) < tostring(b.id)
    end)
    local total = #rows
    local pages = math.max(1, math.ceil(total / LA.PAGE))
    if page > pages then page = pages end
    local items = {}
    for i = (page - 1) * LA.PAGE + 1, math.min(total, page * LA.PAGE) do
        items[#items + 1] = LA.publicRow(rows[i], account, admin, n[rows[i]])
    end
    res.counts, res.items, res.page, res.pages, res.total = counts, items, page, pages, total
    if admin then
        local list = {}
        for cat in pairs(cats) do list[#list + 1] = cat end
        EC.sortSafe(list, function(a, b) return a < b end)
        res.categories = list
    end
end

local function handle(player, args, admin)
    local command = admin and "admin.requests" or "listing.requests"
    args = type(args) == "table" and args or {}
    local requestId = str(args.requestId, LA.REQUEST_ID_MAX) and args.requestId or nil
    local action = args.action == nil and "list" or args.action
    local known = (admin and ADMIN_ACTIONS or PLAYER_ACTIONS)[action] == true
    if admin and not A.gate(player, command, known and action ~= "list", requestId) then return end
    local account = S.principal(player)
    local ok, err = true, nil
    if not requestId or not known or (action ~= "list" and not onlyKnown(args, ACTION_KEYS[action])) then
        ok, err = false, "invalid_args"
    elseif action ~= "list" and not account then
        ok, err = false, "not_ready"   -- no account to act for: nothing is written
    elseif action ~= "list" then
        if admin then ok, err = adminAct(player, args, action, requestId)
        else ok, err = playerAct(player, account, args, action, requestId) end
        ok = ok == true
    end
    -- read after the change, so the counts and the page already show it
    local res = LA.summary(account, admin)
    local infoErr = res.error
    if ok and action == "list" and infoErr then ok, err = false, infoErr end
    -- a write that went through keeps ok = true; the read after it may still have failed
    res.requestId, res.ok, res.error = requestId, ok, (not ok) and (err or "invalid_args") or infoErr
    if err == "read_failed" or infoErr == "read_failed" then
        -- an unreadable file is not an empty one: no case, no count, nothing partial
        res.mineCount, res.supportCount, res.unread, res.pending = 0, 0, 0, 0
        res.counts = { pending = 0, allowed = 0, denied = 0, mine = 0, done = 0 }
        res.items, res.page, res.pages, res.total = {}, 1, 1, 0
        if admin then res.categories = {} end
    else
        if action == "create" and (ok or err == "already_pending") then
            local c = R.latest(args.fullType)
            res.id = c and c.id or nil
        end
        listInto(res, args, account, admin)
    end
    if admin then res.perms = { read = true, write = A.isAdmin(player) } end
    S.reply(player, command, res)
end

S.handlers["listing.requests"] = function(player, args) handle(player, args, false) end
S.handlers["admin.requests"] = function(player, args) handle(player, args, true) end

return LA
