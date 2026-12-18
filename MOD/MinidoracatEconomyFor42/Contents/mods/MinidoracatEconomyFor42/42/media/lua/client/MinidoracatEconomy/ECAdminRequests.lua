-- MinidoracatEconomyFor42 -- admin review of the players' listing requests (client). Adds exactly
-- one namespace: C.AdminRequests.
--
--   C.AdminRequests.create(wl)
--       an initialised ISPanel child of the whitelist page `wl` (its "requests" view), NOT added:
--       the page addChild's it, positions it and shows it exactly while that view is up.
--   C.AdminRequests.errorText(code, detail)
--       a refusal of admin.requests / of a category batch, in words (the request codes first,
--       then the admin and file codes).
--
-- The transport is its own: admin.requests goes out through C.listingRequest(args, true) and
-- comes back through C.onListing(kind == "admin"), never through the admin controller's command
-- table (two handlers for one reply would fight). One request in flight, the next no sooner than
-- COOLDOWN_MS after the previous reply (the server drops a repeat inside 500 ms without an
-- answer), TIMEOUT_MS before a missing answer is reported. A write whose answer never came is an
-- unknown outcome: it is said so, the state is read again and nothing is resent.
--
-- What the admin decides is always a batch the admin built by hand: at most MAX_PICK cases, no
-- select-all, each sent as {id, rev, fullType} so a case another admin closed (or one that was
-- raised again) is refused as a whole by the server instead of being decided blind. Every
-- decision and every switch pass through an inline confirm step first.

require "ISUI/ISPanel"
require "ISUI/ISComboBox"
require "MinidoracatEconomy/ECWidgets"
require "MinidoracatEconomy/ECPanelWidgets"
require "MinidoracatEconomy/ECItemPicker"

local EC = MinidoracatEconomy
local C = EC.Client
local U = C.UI

local P = {}
C.AdminRequests = P

local PAD, T = U.PAD, U.T
local fontH = U.fontH
local fill, text = U.fill, U.text
local textWidth, fitText = U.textWidth, U.fitText
local Button = U.Button

local MAX_PICK = 20
local COOLDOWN_MS, TIMEOUT_MS, SEARCH_PAUSE_MS = 650, 8000, 400
local TABS = { "pending", "done" }
local TAB_KEY = { pending = "RequestAdmin_TabPending", done = "RequestAdmin_TabDone" }
local SORTS = { "old", "many", "new" }
local SORT_KEY = { old = "RequestAdmin_SortOld", many = "RequestAdmin_SortMany", new = "RequestAdmin_SortNew" }
local REASONS = { "policy", "supply", "compatibility" }

local function tr(key) return getText(T .. key) end
local function lineH() return fontH.small + 6 end
local function entryH() return math.max(26, fontH.small + 12) end
local function chipH() return math.max(24, fontH.small + 6) end

function P.errorText(code, detail)
    local own = type(code) == "string" and getTextOrNull(T .. "RequestAdmin_Error_" .. code) or nil
    return own or U.fileErrorText(code, detail)
end

local function reasonText(code)
    if code == nil then return nil end
    return getTextOrNull(T .. "RequestAdmin_Reason_" .. tostring(code))
        or getTextOrNull(T .. "Request_Reason_" .. tostring(code)) or tostring(code)
end

local function onOff(on) return tr(on and "RequestAdmin_On" or "RequestAdmin_Off") end

-- ---------- the admin audit page's words for these lines (action "whitelist") ----------
-- field "requests": target names the switch, before/after are "on"/"off". field "allow"/"deny":
-- target is the decision's batch id (kept verbatim, never read as an item), with count and source
-- ("game"/"host"); a deny carries its public reason. field "category"/"type" with a count is a
-- whitelist batch (target "categories"/"types"), so the target shows the count, not a name.
-- Each returns nil for a line it does not word, and the page falls back to its own wording.

local SWITCH_KEY = { enabled = "RequestAdmin_Enabled", requireApproval = "RequestAdmin_Approval",
    external = "RequestAdmin_External" }
-- The three switches in the order the row, the confirm step and the keyboard walk them, and the
-- stem of each one's confirm note (<stem>OnNote / <stem>OffNote).
local SWITCHES = { "enabled", "requireApproval", "external" }
local NOTE_KEY = { enabled = "RequestAdmin_Enable", requireApproval = "RequestAdmin_Approval",
    external = "RequestAdmin_External" }

-- A switch's state in the summary. requireApproval is on unless the server says false, so a
-- reply without it (or no reply yet) never shows review as switched off.
local function switchOn(info, field)
    if field == "requireApproval" then return info == nil or info.requireApproval ~= false end
    return info ~= nil and info[field] == true
end

local function switchText(code)
    local key = SWITCH_KEY[tostring(code)]
    return key and tr(key) or U.unknownText("requests switch", code)
end

local function onOffCode(code)
    if code == "on" or code == "off" then return onOff(code == "on") end
    return U.unknownText("requests switch value", code)
end

local function countText(count)
    local n = tonumber(count)
    return n ~= nil and tostring(math.floor(n)) or "-"
end

function P.auditTarget(field, target, count)
    if field == "requests" then return switchText(target) end
    if field == "allow" or field == "deny" then return tostring(target or "-") end
    if count ~= nil and (field == "category" or field == "type") then
        return getText(T .. "Detail_Line", tr("Admin_Audit_Field_" .. field), countText(count))
    end
    return nil
end

function P.auditChange(e)
    if e.field == "requests" then
        return getText(T .. "Admin_Audit_Change", switchText(e.target), onOffCode(e.before), onOffCode(e.after))
    end
    if e.field == "allow" or e.field == "deny" then
        local status = tr(e.field == "allow" and "RequestAdmin_Status_allowed" or "RequestAdmin_Status_denied")
        local source = getTextOrNull(T .. "RequestAdmin_Source_" .. tostring(e.source))
            or U.unknownText("request source", e.source)
        return getText(T .. "Paren", getText(T .. "Detail_Line", status, countText(e.count)), source)
    end
    return nil
end

function P.auditReason(e)
    if e.field ~= "deny" or e.reason == nil then return nil end
    return getTextOrNull(T .. "RequestAdmin_Reason_" .. tostring(e.reason))
        or U.unknownText("request reason", e.reason)
end

-- ---------- cells ----------

-- One case: the checkbox (pending rows only), the item over its code and category, a third line
-- with when it was raised or how it was closed, and the supporter count / status on the right.
local Cell = ISPanel:derive("MinidoracatEconomyAdminRequestCell")

function Cell:render()
    local e = self.entry
    if not e then return end
    if self.list:isSelected(self.index) then fill(self, 0, 0, self.width, self.height, "selected", "rect")
    elseif self.index % 2 == 0 then fill(self, 0, 0, self.width, self.height, "card", "rect") end
    local off = self.list.optionsDisabled == true
    if e.boxX then C.AdminWhitelist.paintCheck(self, e.boxX, e.boxY, e.boxSize, e.checked, off) end
    if e.icon then
        local ok = pcall(self.drawTextureScaled, self, e.icon, e.iconX, e.iconY, e.iconSize, e.iconSize, 1, 1, 1, 1)
        if not ok then e.icon = nil end
    end
    text(self, e.nameText, e.nameX, e.line1Y, "text")
    text(self, e.metaText, e.nameX, e.line2Y, "textFaint")
    if e.line3Text then text(self, e.line3Text, e.nameX, e.line3Y, "textFaint") end
    if e.rightText then text(self, e.rightText, e.rightX, e.line1Y, e.rightToken or "textMuted") end
end

local Page = ISPanel:derive("MinidoracatEconomyAdminRequestsPage")

-- ----- controls -----

function Page:createChildren()
    local function chip(label, handler, internal, ...)
        local style = ...
        local b = Button.create(0, 0, textWidth(label) + 20, 22, label, self, handler, style or "chip")
        b.internal = internal
        self:addChild(b)
        return b
    end
    self.enabledButton = chip(tr("RequestAdmin_Enabled"), Page.onToggle, "enabled")
    self.approvalButton = chip(tr("RequestAdmin_Approval"), Page.onToggle, "requireApproval")
    self.externalButton = chip(tr("RequestAdmin_External"), Page.onToggle, "external")
    self.refreshButton = chip(tr("Admin_Refresh"), Page.onRefresh, "refresh")
    self.switchButtons = { self.enabledButton, self.approvalButton, self.externalButton }
    self.settingButtons = { self.enabledButton, self.approvalButton, self.externalButton, self.refreshButton }
    -- a narrow page or a long translation splits the row in two rather than cutting the states off
    self.settingRows = { { self.enabledButton, self.approvalButton }, { self.externalButton, self.refreshButton } }
    self.tabButtons, self.sortButtons, self.reasonButtons = {}, {}, {}
    for _, tab in ipairs(TABS) do
        self.tabButtons[#self.tabButtons + 1] = chip(getText(T .. TAB_KEY[tab], "0"), Page.onTab, tab)
    end
    for _, sort in ipairs(SORTS) do
        self.sortButtons[#self.sortButtons + 1] = chip(tr(SORT_KEY[sort]), Page.onSort, sort)
    end
    self.filterButtons = {}
    for _, b in ipairs(self.tabButtons) do self.filterButtons[#self.filterButtons + 1] = b end
    for _, b in ipairs(self.sortButtons) do self.filterButtons[#self.filterButtons + 1] = b end

    self.searchEntry = U.newEntry(240, entryH(), { maxLen = 64, clear = true,
        placeholder = tr("RequestAdmin_Search") })
    self:addChild(self.searchEntry)

    local combo = ISComboBox:new(0, 0, 160, entryH(), self, Page.onCategoryPicked)
    combo:initialise()
    combo:instantiate()
    combo.doRepaintStencil = true
    combo.backgroundColor = U.color("well")
    combo.borderColor = U.color("border")
    combo.textColor = U.color("text")
    combo.backgroundColorMouseOver = U.color("hover")
    combo:addOptionWithData(tr("Filter_All"), "")
    self.categoryCombo = combo
    self:addChild(combo)

    self.list = U.newTable(Cell, lineH() * 3 + 8)
    -- a click, Enter or A on a row is its checkbox; Space is too (the arrows keep walking rows)
    self.list.onSelect = function(_, item) if item then self:toggleCase(item.id) end end
    self.list.onFocusKey = function(list, key)
        if key ~= Keyboard.KEY_SPACE then return false end
        local index = list:getSelectedIndex()
        local item = type(index) == "number" and list.items[index] or nil
        if item then self:toggleCase(item.id) end
        return true
    end
    self:addChild(self.list)

    self.prevButton = chip(tr("Market_Prev"), Page.onPage, -1)
    self.nextButton = chip(tr("Market_Next"), Page.onPage, 1)
    self.allowButton = chip(tr("RequestAdmin_Allow"), Page.onAllow, "allow", "primary")
    self.denyButton = chip(tr("RequestAdmin_Deny"), Page.onDeny, "deny", "danger")
    self.footButtons = { self.prevButton, self.nextButton, self.allowButton, self.denyButton }

    -- the confirm step: the batch being decided, the public reason of a decline, back / confirm
    self.confirmList = U.newTable(Cell, lineH() * 2 + 8)
    self.confirmList.onSelect = function() end
    self:addChild(self.confirmList)
    for _, code in ipairs(REASONS) do
        self.reasonButtons[#self.reasonButtons + 1] = chip(tr("RequestAdmin_Reason_" .. code), Page.onReason, code)
    end
    self.backButton = chip(tr("RequestAdmin_Back"), Page.onCancel, "back")
    self.confirmButton = chip(tr("RequestAdmin_DoConfig"), Page.onConfirm, "confirm", "primary")
    self.confirmButtons = { self.backButton, self.confirmButton }
    self:layout()
end

-- ----- state helpers -----

function Page:info() return type(self.data) == "table" and self.data or nil end

function Page:canWrite()
    return self.admin:writeAllowed() and self.sent == nil and type(C.listingRequest) == "function"
end

function Page:invalidateKeyboard()
    if C.Keyboard and C.Keyboard.invalidate then pcall(C.Keyboard.invalidate, self.admin.owner) end
end

function Page:say(textValue, ...)
    local isError = ...
    self.admin.message = { text = textValue, error = isError == true }
end

-- A filter that changes which cases are on screen drops the batch: a pick the admin can no
-- longer see is never decided along with the visible ones.
function Page:clearPicks(noticeKey)
    local had = self.checkedCount > 0
    self.checked, self.checkedCount, self.pickMeta = {}, 0, {}
    self.pickRuleRev, self.pickPending = nil, nil
    if had and noticeKey then self:say(tr(noticeKey)) end
    return had
end

function Page:toggleCase(id)
    if self.confirm ~= nil or not self:canWrite() then return false end
    local row = nil
    for _, item in ipairs(self.list.items or {}) do
        if item.id == id then row = item end
    end
    if row == nil or not row.checkable then return false end
    if self.checked[id] then
        self.checked[id] = nil
        self.pickMeta[id] = nil
        self.checkedCount = self.checkedCount - 1
    else
        if self.checkedCount >= MAX_PICK then
            self:say(getText(T .. "RequestAdmin_PickLimit", tostring(MAX_PICK)), true)
            return false
        end
        -- where the pick was seen (page and sort) and on which rules: reconcile checks every pick
        -- against those, since a pending page only ever lists cases still pending
        local info = self:info() or {}
        if self.checkedCount == 0 then self.pickRuleRev = info.ruleRev end
        self.pickPending = tonumber(info.pending)
        self.checked[id] = row.raw
        self.pickMeta[id] = { page = self.page, sort = self.sort }
        self.checkedCount = self.checkedCount + 1
    end
    row.checked = self.checked[id] ~= nil
    self:layout()
    return true
end

-- ----- transport -----

function Page:listArgs(args)
    args = args or { action = "list" }
    args.tab, args.sort, args.page = self.tab, self.sort, self.page
    args.category, args.query = self.category, self.query
    if self.query ~= nil then args.types = (C.ItemPicker.queryTypes(self.query)) end
    return args
end

function Page:transmit(args)
    if type(C.listingRequest) ~= "function" then
        self.unavailable = true
        return false
    end
    local now = EC.now()
    if self.sent ~= nil or now - (self.doneAt or 0) < COOLDOWN_MS then return false end
    P.seq = (P.seq or 0) + 1
    args.requestId = "rqa-" .. tostring(now) .. "-" .. tostring(P.seq)
    if C.listingRequest(args, true) == false then return false end
    self.sent = { requestId = args.requestId, action = args.action, at = now,
        count = type(args.cases) == "table" and #args.cases or 0 }
    self.timedOut = false
    self:updateEnabled()
    return true
end

-- A read is a wish, not a send: the latest one goes out when the slot and the cooldown allow.
function Page:read()
    self.wantRead = true
    self:pump(EC.now())
end

function Page:pump(now)
    if not self.wantRead or self.sent ~= nil or now - (self.doneAt or 0) < COOLDOWN_MS then return end
    self.wantRead = false
    if not self.admin:readAllowed() then return end
    self:transmit(self:listArgs(nil))
end

-- Writes carry the list the admin is looking at, so the one reply redraws that very page.
function Page:sendWrite(args)
    if not self:canWrite() then return false end
    if not self:transmit(self:listArgs(args)) then
        self:say(tr("Admin_Throttled"), true)
        return false
    end
    self.wantRead = false
    return true
end

-- kind "admin" (C.onListing): the reply of admin.requests. A refusal of the gate carries nothing
-- but the code; every other answer carries the summary and the page, a refused write included.
function Page:onReply(args)
    if type(args) ~= "table" then return end
    local req = nil
    if self.sent ~= nil and args.requestId == self.sent.requestId then req = self.sent end
    if req == nil and self.unknown ~= nil and args.requestId == self.unknown.requestId then req = self.unknown end
    if req == nil then return end
    if req == self.sent then self.sent = nil end
    if req == self.unknown then self.unknown = nil end
    self.doneAt = EC.now()
    -- an unreadable case file comes with an empty page and zero counts: it is shown as the error
    -- it is, never as "no requests", and no pick is judged against that empty page
    local unreadable = args.error == "read_failed"
    if type(args.items) == "table" then
        self.data = args
        self.page = tonumber(args.page) or self.page
        self.admin:noteRequests(args)
    end
    local write = req.action ~= "list"
    if args.ok == false then
        local body = P.errorText(args.error, args.detail)
        if req.action == "list" then self.readError = body end
        if write and (args.error == "case_stale" or args.error == "whitelist_stale") then
            self.confirm = nil
            -- a stale switch confirm says nothing about the picked cases
            if req.action ~= "configure" then self:clearPicks(nil) end
            body = tr("RequestAdmin_Error_case_stale")
        end
        self:say(body, true)
    else
        self.readError = nil
        if req.action == "allow" or req.action == "deny" then
            self:say(getText(T .. (req.action == "allow" and "RequestAdmin_Allowed" or "RequestAdmin_Denied"),
                tostring(req.count)))
            self.confirm = nil
            self.reason = nil
            self:clearPicks(nil)
        elseif req.action == "configure" then
            self:say(tr("RequestAdmin_Configured"))
            self.confirm = nil
        end
    end
    if unreadable then self.readError = P.errorText("read_failed", nil) end
    self:reconcile()
    self:syncCategories()
    self:layout()
    self:invalidateKeyboard()
end

-- A picked case the new page shows as closed or raised again (another admin, the host tool, a
-- rule change) drops the whole batch: the admin re-picks from what is actually pending. A switch
-- confirm opened on a settings revision the server has since moved past is withdrawn the same
-- way: the admin confirms again against what is now in force, never the pair seen before.
function Page:reconcile()
    local c = self.confirm
    if c ~= nil and c.kind == "configure" and self.sent == nil then
        local info = self:info()
        if info == nil or info.configRev ~= c.configRev then
            self.confirm = nil
            self:say(tr("RequestAdmin_Error_case_stale"), true)
        end
    end
    if self.checkedCount == 0 or self.readError ~= nil or self.data == nil then return end
    -- A pending page lists only what is still pending, so a pick another admin or the host tool
    -- decided simply disappears. A pick is dropped (the whole batch, conservatively) when the
    -- rules moved since it was made, when its row changed, when the page it was seen on (same
    -- sort) no longer lists it, or when the pending total fell while a pick is out of sight.
    local data = self.data
    local stale = data.ruleRev ~= self.pickRuleRev
    local onPage = {}
    for _, r in ipairs(data.items or {}) do
        onPage[r.id] = true
        local mine = self.checked[r.id]
        if mine and (r.status ~= "pending" or r.rev ~= mine.rev) then stale = true end
    end
    local pending = tonumber(data.pending)
    local page = tonumber(data.page) or self.page
    for id, meta in pairs(self.pickMeta) do
        if not onPage[id] then
            if meta.page == page and meta.sort == self.sort then stale = true end
            if pending ~= nil and self.pickPending ~= nil and pending < self.pickPending then stale = true end
        end
    end
    self.pickPending = pending
    if not stale then return end
    if self.confirm ~= nil and self.confirm.kind ~= "configure" then self.confirm = nil end
    self:clearPicks("RequestAdmin_PicksStale")
end

function Page:onChanged()
    if self:getIsVisible() then self:read() else self.dirty = true end
end

function Page:tick(now)
    local sent = self.sent
    if sent ~= nil and now - sent.at >= TIMEOUT_MS then
        self.sent = nil
        self.doneAt = now
        if sent.action == "list" then
            self.timedOut = true
            self:say(tr("RequestAdmin_Timeout"), true)
        else
            -- the answer may still come (matched by self.unknown); nothing is sent again
            self.unknown = sent
            self.confirm = nil
            self:clearPicks(nil)
            self:say(tr("RequestAdmin_Unknown"), true)
            self.wantRead = true
        end
        self:layout()
    end
    local typed = U.entryText(self.searchEntry)
    if typed ~= self.searchSeen then
        self.searchSeen = typed
        self.searchAt = now
    end
    if self.searchAt ~= nil and now - self.searchAt >= SEARCH_PAUSE_MS then
        self.searchAt = nil
        local raw = string.match(self.searchSeen or "", "^%s*(.-)%s*$")
        local q = raw ~= "" and raw or nil
        if q ~= self.query then
            self.query = q
            self.page = 1
            self:clearPicks("RequestAdmin_PicksCleared")
            self:read()
        end
    end
    self:pump(now)
end

-- ----- actions (the hooks the E2E scenario drives too) -----

function Page:setTab(tab)
    if self.tab == tab or TAB_KEY[tab] == nil then return end
    self.tab, self.page = tab, 1
    self:clearPicks("RequestAdmin_PicksCleared")
    self:layout()
    self:read()
end

function Page:setSort(sort)
    if self.sort == sort or SORT_KEY[sort] == nil then return end
    self.sort, self.page = sort, 1
    self:layout()
    self:read()
end

function Page:setPage(n)
    local pages = self.data and tonumber(self.data.pages) or 1
    n = math.max(1, math.min(pages, math.floor(tonumber(n) or 1)))
    if n == self.page then return end
    self.page = n
    self:layout()
    self:read()
end

function Page:setCategory(cat)
    if cat == "" then cat = nil end
    if cat == self.category then return end
    self.category, self.page = cat, 1
    self:clearPicks("RequestAdmin_PicksCleared")
    self:syncCategories()
    self:layout()
    self:read()
end

function Page:setReason(code)
    for _, c in ipairs(REASONS) do
        if c == code then self.reason = code end
    end
    self:layout()
end

function Page:onTab(button) self:setTab(button.internal) end
function Page:onSort(button) self:setSort(button.internal) end
function Page:onPage(button) self:setPage(self.page + button.internal) end
function Page:onReason(button) self:setReason(button.internal) end

function Page:onRefresh()
    self.dirty = false
    self:read()
end

function Page:onCategoryPicked()
    local combo = self.categoryCombo
    self:setCategory(combo:getOptionData(combo.selected))
end

-- The switch chips never write by themselves: each one opens the confirm step for that one switch.
-- The write names only that field, its new value and the settings revision the confirm was opened
-- on (info.configRev), so the other switches are never rewritten from a stale view; the confirm
-- keeps all three as they will stand. A settings file the server flags (settingsError) does not
-- lock them: a confirmed change is how an admin rewrites that file.
function Page:onToggle(button)
    local info = self:info()
    local field = button.internal
    if info == nil or type(info.configRev) ~= "string" or not self:canWrite() or self.confirm ~= nil
        or SWITCH_KEY[field] == nil then return end
    local c = { kind = "configure", field = field, configRev = info.configRev }
    for _, f in ipairs(SWITCHES) do c[f] = switchOn(info, f) end
    c[field] = not c[field]
    c.value = c[field]
    self.confirm = c
    self:layout()
    self:invalidateKeyboard()
end

function Page:openDecision(kind)
    if self.checkedCount == 0 or not self:canWrite() or self.confirm ~= nil then return end
    local info = self:info()
    if info == nil or info.ruleRev == nil then
        self:say(tr("RequestAdmin_NoRuleRev"), true)
        return
    end
    local cases = {}
    for _, raw in pairs(self.checked) do cases[#cases + 1] = raw end
    EC.sortSafe(cases, function(a, b) return tostring(a.id) < tostring(b.id) end)
    self.confirm = { kind = kind, cases = cases, ruleRev = info.ruleRev }
    -- a decline's public reason is chosen anew for every batch, never carried over
    self.reason = nil
    self:layout()
    self.confirmList:setSelectedIndex(1)
    self:invalidateKeyboard()
end

function Page:onAllow() self:openDecision("allow") end
function Page:onDeny() self:openDecision("deny") end

function Page:onCancel()
    if self.confirm == nil or self.sent ~= nil then return end
    self.confirm = nil
    self:layout()
    self:invalidateKeyboard()
end

function Page:onConfirm()
    local c = self.confirm
    if c == nil then return end
    if c.kind == "configure" then
        self:sendWrite({ action = "configure", field = c.field, value = c.value, configRev = c.configRev })
    else
        if c.kind == "deny" and self.reason == nil then return end
        local cases = {}
        for i, raw in ipairs(c.cases) do cases[i] = { id = raw.id, rev = raw.rev, fullType = raw.fullType } end
        self:sendWrite({ action = c.kind, cases = cases, ruleRev = c.ruleRev,
            reason = c.kind == "deny" and self.reason or nil })
    end
    self:layout()
end

-- ----- overlay contract -----

function Page:onEscape()
    if self.categoryCombo.expanded then
        C.PanelWidgets.closeCombo(self.categoryCombo)
        return true
    end
    if self.confirm ~= nil and self.sent == nil then
        self:onCancel()
        return true
    end
    return false
end

function Page:keyboardTargets()
    local out = {}
    local function group(label, buttons)
        local shown = {}
        for _, b in ipairs(buttons) do
            if b:getIsVisible() then shown[#shown + 1] = b end
        end
        if #shown > 0 then out[#out + 1] = { kind = "group", label = label, controls = shown } end
    end
    group(tr("RequestAdmin_Settings"), self.settingButtons)
    if self.confirm ~= nil then
        if self.confirm.kind ~= "configure" then
            out[#out + 1] = { kind = "list", label = tr("RequestAdmin_ListLabel"), control = self.confirmList }
        end
        group(tr("RequestAdmin_ReasonLabel"), self.reasonButtons)
        group(tr("RequestAdmin_Decide"), self.confirmButtons)
        return out
    end
    group(tr("RequestAdmin_Filters"), self.filterButtons)
    out[#out + 1] = { kind = "entry", control = self.searchEntry._entry, frame = self.searchEntry,
        label = tr("Wanted_Search") }
    out[#out + 1] = { kind = "combo", control = self.categoryCombo, label = tr("Shop_Category") }
    out[#out + 1] = { kind = "list", label = tr("RequestAdmin_ListLabel"), control = self.list }
    group(tr("RequestAdmin_Decide"), self.footButtons)
    return out
end

-- ----- rows -----

function Page:syncCategories()
    local cats = self.data and self.data.categories
    local list = {}
    for _, cat in ipairs(type(cats) == "table" and cats or {}) do
        if type(cat) == "string" then list[#list + 1] = cat end
    end
    -- the filter in force stays a choice even when no case carries it any more
    if self.category ~= nil then
        local seen = false
        for _, cat in ipairs(list) do seen = seen or cat == self.category end
        if not seen then list[#list + 1] = self.category end
    end
    local sig = table.concat(list, "\1") .. "\2" .. tostring(self.category)
    if sig == self.categorySig then return end
    self.categorySig = sig
    local combo = self.categoryCombo
    C.PanelWidgets.closeCombo(combo)
    combo:clear()
    combo:addOptionWithData(tr("Filter_All"), "")
    combo.selected = 1
    for i, cat in ipairs(list) do
        combo:addOptionWithData(U.itemCategoryText(cat), cat)
        if cat == self.category then combo.selected = i + 1 end
    end
end

function Page:caseRow(r, width, rowHeight, three)
    local lh = lineH()
    local write = self.admin:writeAllowed()
    local pending = r.status == "pending"
    local e = { id = r.id, raw = r, checkable = pending and write and three, checked = self.checked[r.id] ~= nil,
        rev = r.rev, fullType = r.fullType, category = r.category, status = r.status,
        supporters = tonumber(r.supporters) or 0, requestedAt = r.requestedAt, closedAt = r.closedAt,
        reason = r.reason, source = r.source, retryAt = r.retryAt,
        line1Y = 4, line2Y = 4 + lh, line3Y = 4 + lh * 2 }
    local x = PAD
    if e.checkable then
        e.boxSize = math.min(math.max(14, fontH.small + 4), 24)
        e.boxX, e.boxY = x, math.max(2, math.floor((rowHeight - e.boxSize) / 2))
        x = x + e.boxSize + 8
    end
    e.iconSize = math.min(math.max(12, lh * 2 - 6), 28)
    e.iconX, e.iconY = x, 4
    e.icon = U.itemTexture(r.fullType)
    e.nameX = x + e.iconSize + 6
    if pending then
        e.rightText = getText(T .. "RequestAdmin_Supporters", tostring(e.supporters))
        e.rightToken = "text"
    else
        e.rightText = getTextOrNull(T .. "RequestAdmin_Status_" .. tostring(r.status)) or tostring(r.status)
        e.rightToken = r.status == "allowed" and "positive" or "textMuted"
    end
    e.rightX = math.max(e.nameX + 40, width - PAD - textWidth(e.rightText))
    local textW = math.max(0, e.rightX - 8 - e.nameX)
    e.nameText = fitText(U.itemName(r.fullType), textW)
    local meta = tostring(r.fullType) .. " / " .. U.itemCategoryText(r.category)
    if not three then meta = meta .. " / " .. e.rightText end
    e.metaText = fitText(meta, math.max(0, width - PAD - e.nameX))
    if three then
        local parts
        if pending then
            parts = getText(T .. "RequestAdmin_Requested", U.stampText(r.requestedAt, self.admin.offsetMin))
        else
            parts = getText(T .. "RequestAdmin_ClosedAt", U.stampText(r.closedAt, self.admin.offsetMin))
            local source = r.source and getTextOrNull(T .. "RequestAdmin_Source_" .. tostring(r.source))
            if source then parts = parts .. " / " .. source end
            local reason = reasonText(r.reason)
            if reason then parts = parts .. " / " .. reason end
            if type(r.retryAt) == "number" then
                parts = parts .. " / " .. getText(T .. "RequestAdmin_Retry", U.stampText(r.retryAt, self.admin.offsetMin))
            end
        end
        e.line3Text = fitText(parts, math.max(0, width - PAD - e.nameX))
    end
    return e
end

function Page:rebuild()
    local rows = {}
    local width = math.max(120, self.list.width - 12)   -- 12 = the scrollbar gutter
    for _, r in ipairs(self.data and self.data.items or {}) do
        if type(r) == "table" and r.id ~= nil then
            rows[#rows + 1] = self:caseRow(r, width, self.list.rowHeight, true)
        end
    end
    local keep = self.list:getSelectedIndex()
    self.list:setItems(rows)
    if type(keep) == "number" and keep <= #rows then self.list:setSelectedIndex(keep) end
    local picked = {}
    local c = self.confirm
    if c ~= nil and c.cases ~= nil then
        local cw = math.max(120, self.confirmList.width - 12)
        for _, r in ipairs(c.cases) do picked[#picked + 1] = self:caseRow(r, cw, self.confirmList.rowHeight, false) end
    end
    self.confirmList:setItems(picked)
end

-- ----- enabling -----

function Page:updateEnabled()
    local read = self.admin:readAllowed()
    local api = type(C.listingRequest) == "function"
    local busy = self.sent ~= nil
    local confirm = self.confirm ~= nil
    local info = self:info()
    local write = self.admin:writeAllowed() and api and not busy
    local idle = read and api and not confirm
    local configurable = write and info ~= nil and type(info.configRev) == "string" and not confirm
    for _, b in ipairs(self.switchButtons) do b:setEnable(configurable) end
    self.refreshButton:setEnable(idle and not busy)
    for _, b in ipairs(self.filterButtons) do b:setEnable(idle) end
    U.setEntryEditable(self.searchEntry, idle)
    self.categoryCombo.disabled = not idle
    local pages = info and tonumber(info.pages) or 1
    self.prevButton:setEnable(idle and not busy and self.page > 1)
    self.nextButton:setEnable(idle and not busy and self.page < pages)
    local decide = write and not confirm and self.checkedCount > 0 and info ~= nil and info.ruleRev ~= nil
        and self.readError == nil
    self.allowButton:setEnable(decide)
    self.denyButton:setEnable(decide)
    self.list.optionsDisabled = not write
    for _, b in ipairs(self.reasonButtons) do
        b:setEnable(not busy)
        b.active = b.internal == self.reason
    end
    self.backButton:setEnable(not busy)
    local c = self.confirm
    self.confirmButton:setEnable(write and c ~= nil and (c.kind ~= "deny" or self.reason ~= nil))
end

-- ----- geometry -----

function Page:summaryText()
    local info = self:info()
    if type(C.listingRequest) ~= "function" or self.unavailable then return tr("RequestAdmin_Unavailable"), "errorText" end
    if self.readError then return self.readError, "errorText" end
    if self.timedOut and info == nil then return tr("RequestAdmin_Timeout"), "errorText" end
    if info == nil then return tr("Admin_Loading"), "textFaint" end
    local parts = getText(T .. "RequestAdmin_Pending", tostring(tonumber(info.pending) or 0))
    if info.ruleRev == nil then return parts .. "   " .. tr("RequestAdmin_NoRuleRev"), "warn" end
    if info.settingsError == true then return parts .. "   " .. tr("RequestAdmin_SettingsError"), "warn" end
    if info.requireApproval == false then return parts .. "   " .. tr("RequestAdmin_ApprovalOff"), "warn" end
    if info.enabled ~= true then return parts .. "   " .. tr("RequestAdmin_DisabledNote"), "warn" end
    if not self.admin:writeAllowed() then return parts .. "   " .. tr("Admin_Wl_ReadOnly"), "textFaint" end
    return parts .. "   " .. tr("RequestAdmin_Hint"), "textFaint"
end

function Page:confirmLines(width)
    local c = self.confirm
    local lines = {}
    local function add(s, token, ...)
        local most = ...
        for _, line in ipairs(U.wrapText(s, width, most or 4)) do lines[#lines + 1] = { text = line, token = token } end
    end
    if c.kind == "configure" then
        local info = self:info()
        add(tr("RequestAdmin_ConfigTitle"), "text")
        for _, f in ipairs(SWITCHES) do
            add(getText(T .. "Detail_Line", tr(SWITCH_KEY[f]), onOff(switchOn(info, f)) .. " -> " .. onOff(c[f])),
                c.field == f and "accent" or "textMuted")
        end
        -- the review note carries the scope (safe items only, a decline is no ban): never cut short
        local note = NOTE_KEY[c.field] .. (c.value and "OnNote" or "OffNote")
        if c.field == "enabled" and not c.requireApproval then note = "RequestAdmin_ApprovalOff" end
        add(tr(note), "textFaint", 8)
        if info ~= nil and info.settingsError == true then add(tr("RequestAdmin_SettingsError"), "warn") end
    else
        add(getText(T .. (c.kind == "allow" and "RequestAdmin_ConfirmAllow" or "RequestAdmin_ConfirmDeny"),
            tostring(#c.cases)), "text")
        add(tr(c.kind == "allow" and "RequestAdmin_AllowNote" or "RequestAdmin_DenyNote"), "textFaint")
        add(tr("RequestAdmin_Whole"), "textFaint")
    end
    return lines
end

local function chipRow(buttons, visible, x, y, width, height)
    C.AdminWhitelist.chipRow(buttons, visible, x, y, width, height)
end

function Page:layout()
    local w, h = self.width, self.height
    local lh, eh, ch = lineH(), entryH(), chipH()
    local g = {}
    self.g = g
    local on = self:getIsVisible()
    local c = self.confirm
    local listing = on and c == nil
    local info = self:info()

    -- row 1: the three switches (their state in the label) and the re-read; two rows when the
    -- labels do not fit side by side
    local need = 0
    for _, b in ipairs(self.switchButtons) do
        local f = b.internal
        b.fullTitle = getText(T .. "Detail_Line", tr(SWITCH_KEY[f]), onOff(switchOn(info, f)))
        b.active = switchOn(info, f)
    end
    for _, b in ipairs(self.settingButtons) do
        b.wanted = true
        need = need + textWidth(b.fullTitle) + 26
    end
    local y = ch + 4
    if need <= w then
        chipRow(self.settingButtons, on, 0, 0, w, ch)
    else
        chipRow(self.settingRows[1], on, 0, 0, w, ch)
        chipRow(self.settingRows[2], on, 0, y, w, ch)
        y = y + ch + 4
    end
    g.topY = y

    -- row 2: the two tabs (with their counts) and the order
    local counts = info and type(info.counts) == "table" and info.counts or {}
    for _, b in ipairs(self.tabButtons) do
        b.fullTitle = getText(T .. TAB_KEY[b.internal], tostring(tonumber(counts[b.internal]) or 0))
        b.active = b.internal == self.tab
        b.wanted = true
    end
    for _, b in ipairs(self.sortButtons) do
        b.active = b.internal == self.sort
        b.wanted = true
    end
    chipRow(self.filterButtons, listing, 0, y, w, ch)

    -- row 3: the search box and the category filter
    local searchY = y + ch + 4
    local search = self.searchEntry
    if not listing and search:isFocused() then search:unfocus() end
    search:setVisible(listing)
    search:setX(0); search:setY(searchY)
    search:setWidth(math.max(120, math.min(280, math.floor(w * 0.4))))
    search:setHeight(eh)
    local combo = self.categoryCombo
    if not listing then C.PanelWidgets.closeCombo(combo) end
    combo:setVisible(listing)
    combo:setX(search.width + PAD); combo:setY(searchY)
    combo:setWidth(math.max(100, math.min(240, w - search.width - PAD)))
    combo:setHeight(eh)
    combo.baseHeight = eh

    -- the summary line, then the list down to the footer row
    local top = listing and (searchY + eh + 4) or y
    g.summaryY = top
    g.summaryW = w
    local listTop = top + lh + 2
    local footY = h - ch
    g.footY = footY

    self.prevButton.wanted, self.nextButton.wanted = true, true
    self.allowButton.wanted, self.denyButton.wanted = true, true
    self.allowButton.fullTitle = tr("RequestAdmin_Allow")
    local pages = info and tonumber(info.pages) or 1
    g.pickedText = getText(T .. "RequestAdmin_PickedCount", tostring(self.checkedCount), tostring(MAX_PICK))
        .. "   " .. getText(T .. "RequestAdmin_Page", tostring(self.page), tostring(pages))
    g.pickedW = textWidth(g.pickedText)
    chipRow(self.footButtons, listing, math.min(g.pickedW + PAD, math.floor(w * 0.45)), footY,
        w - math.min(g.pickedW + PAD, math.floor(w * 0.45)), ch)
    U.placeList(self.list, listing, 0, listTop, w, math.max(lh, footY - 4 - listTop))
    g.emptyY = listTop + 4

    -- the confirm step: its sentences, the batch, the reason (decline only), back / confirm
    g.confirm = nil
    local deny = c ~= nil and c.kind == "deny"
    if on and c ~= nil then
        g.confirm = self:confirmLines(math.max(60, w))
        local cy = y + #g.confirm * (lh - 2) + 6
        g.reasonLabelY = cy
        if deny then
            cy = cy + lh
            for _, b in ipairs(self.reasonButtons) do b.wanted = true end
            chipRow(self.reasonButtons, true, 0, cy, w, ch)
            cy = cy + ch + 6
        else
            chipRow(self.reasonButtons, false, 0, cy, w, ch)
        end
        local confirmKey = c.kind == "configure" and "RequestAdmin_DoConfig"
            or (c.kind == "allow" and "RequestAdmin_DoAllow" or "RequestAdmin_DoDeny")
        self.confirmButton.fullTitle = getText(T .. confirmKey, tostring(c.cases and #c.cases or 0))
        self.confirmButton.style = deny and "danger" or "primary"
        for _, b in ipairs(self.confirmButtons) do b.wanted = true end
        chipRow(self.confirmButtons, true, 0, footY, w, ch)
        U.placeList(self.confirmList, c.kind ~= "configure", 0, cy, w, math.max(lh, footY - 4 - cy))
    else
        chipRow(self.reasonButtons, false, 0, 0, w, ch)
        chipRow(self.confirmButtons, false, 0, 0, w, ch)
        U.placeList(self.confirmList, false, 0, 0, w, lh)
    end
    self:rebuild()
    self:updateEnabled()
end

function Page:resize(width, height)
    if self.width ~= width then self:setWidth(width) end
    if self.height ~= height then self:setHeight(height) end
    self:layout()
end

-- ----- drawing -----

function Page:prerender()
    local g = self.g
    if g == nil then return end
    local lh = lineH()
    if g.confirm then
        local y = g.topY
        for _, line in ipairs(g.confirm) do
            text(self, line.text, 0, y, line.token)
            y = y + lh - 2
        end
        if self.confirm.kind == "deny" then
            text(self, tr("RequestAdmin_ReasonLabel"), 0, g.reasonLabelY, "textMuted")
        end
        return
    end
    local summary, token = self:summaryText()
    text(self, fitText(summary, math.max(0, g.summaryW)), 0, g.summaryY, token)
    text(self, fitText(g.pickedText, math.max(0, self.width * 0.45 - PAD)), 0,
        g.footY + math.floor((chipH() - fontH.small) / 2), self.checkedCount > 0 and "accent" or "textFaint")
    local rows = self.list.items
    if self.data ~= nil and self.readError == nil and (type(rows) ~= "table" or #rows == 0) then
        local empty = (self.query ~= nil or self.category ~= nil) and tr("RequestAdmin_NoMatch") or tr("RequestAdmin_Empty")
        text(self, empty, PAD, g.emptyY, "textFaint")
    end
end

function Page:render() end

-- ----- lifecycle -----

function Page:setVisible(visible)
    local was = self:getIsVisible()
    ISPanel.setVisible(self, visible)
    if not visible then
        pcall(self.searchEntry.unfocus, self.searchEntry)
        C.PanelWidgets.closeCombo(self.categoryCombo)
    end
    if self.list ~= nil and was ~= visible then
        self:layout()
        if visible and (self.data == nil or self.dirty) then
            self.dirty = false
            self:read()
        end
    end
end

-- The permission collapse: every case and the batch go; a request still out is forgotten.
function Page:clear()
    self.data, self.sent, self.unknown = nil, nil, nil
    self.confirm, self.reason = nil, nil
    self.readError, self.timedOut, self.wantRead = nil, false, false
    self:clearPicks(nil)
    self.query, self.category, self.page = nil, nil, 1
    self.searchSeen, self.searchAt = "", nil
    U.setEntryText(self.searchEntry, "")
    self.categorySig = nil
    self:syncCategories()
    self:layout()
end

function Page:dispose()
    self:clear()
    pcall(self.searchEntry.unfocus, self.searchEntry)
    if P.live == self then P.live = nil end
end

-- ---------- module API ----------

function P.create(wl)
    local o = ISPanel:new(0, 0, 600, 300)
    setmetatable(o, Page)
    o.background = false
    o.wl = wl
    o.admin = wl.owner
    o.tab, o.sort, o.page = "pending", "old", 1
    o.checked, o.checkedCount, o.pickMeta = {}, 0, {}
    o.searchSeen = ""
    o:initialise()
    o:instantiate()
    o:setVisible(false)
    P.live = o
    return o
end

-- One listener for the module: the live page (one admin window at a time) takes the admin
-- replies and the server's "something changed" push.
if type(C.onListing) == "function" then
    C.onListing(function(kind, args)
        local page = P.live
        if page == nil then return end
        if kind == "admin" then page:onReply(args)
        elseif kind == "changed" then page:onChanged() end
    end)
end

return P
