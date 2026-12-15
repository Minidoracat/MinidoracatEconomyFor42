-- Legacy wallet access only. This page never creates or splits accounts.
require "ISUI/ISPanel"

if not MinidoracatEconomy or not MinidoracatEconomy.Client or not MinidoracatEconomy.Client.UI then
    require "MinidoracatEconomy/ECWidgets"
end
require "MinidoracatEconomy/ECDetailWindow"

local EC = MinidoracatEconomy
local C = EC.Client
local U = C.UI
local D = C.DetailWindow

local P = {}
C.AdminIdentity = P

local PAD, T = U.PAD, U.T
local CARD_TITLE_H = U.CARD_TITLE_H
local fontH = U.fontH
local fill, text, fitText, textWidth = U.fill, U.text, U.fitText, U.textWidth
local entryText, setEntryEditable = U.entryText, U.setEntryEditable

local COMMAND = "admin.identity"
local QUERY_DEBOUNCE_MS = 650   -- one read per pause in the search box (the server throttles at 500)
local QUERY_MAX = 64           
local GUTTER = 12               -- the list's scrollbar
local function tr(key) return getText(T .. key) end
local function lineH() return fontH.small + 6 end
local function chipH() return math.max(24, fontH.small + 10) end
local function entryH() return math.max(26, fontH.small + 12) end
-- ---------- the page ----------

local Page = ISPanel:derive("MinidoracatEconomyAdminIdentity")

function Page:createChildren()
    local function chip(label, handler, style, internal)
        local b = U.Button.create(0, 0, textWidth(label) + 24, chipH(), label, self, handler, style)
        b.internal, b.fullTitle = internal, label
        self:addChild(b)
        return b
    end
    self.searchEntry = U.newEntry(240, entryH(), { maxLen = QUERY_MAX, clear = true,
        placeholder = tr("Admin_Id_SearchPending") })
    self.searchEntry._entry.target = self
    self.searchEntry._entry.onTextChangeFunction = Page.onSearchTyped
    self.searchEntry._entry.onCommandEntered = function() self:applyQuery() end
    self:addChild(self.searchEntry)
    self.prevButton = chip(tr("Market_Prev"), Page.onPage, "chip", -1)
    self.nextButton = chip(tr("Market_Next"), Page.onPage, "chip", 1)
    self.list = U.newTable(U.framework.Table.TextCell, lineH() + 8)
    -- a row only reads: setSelectedIndex does not fire onSelect, so the arrows walk the rows for
    -- free, and the click and Enter (Focus listActivate) open the record -- in pane mode the
    -- record walks with the arrows too (D.follow)
    self.list.onSelect = function(_, item) self:onRow(item) end
    D.follow(self.list)
    self:addChild(self.list)
    self:layout()
end

function Page:live()
    return self:getIsVisible() and self.owner:readAllowed()
end

function Page:canWrite()
    local s = self.status
    return self:live() and self.owner:writeAllowed() and s ~= nil and not s.unreadable
        and not self.writeFault and not self.isPending(COMMAND)
end

-- A generation changes as soon as the text or page moves, before the debounce. A late reply
-- still frees its own command slot, but cannot put its rows back under the new search.
function Page:sendAction(args)
    if self.isPending(COMMAND) then return false end
    args.requestId = self.newRequestId()
    if args.action == "status" then args.query, args.page = self.query, self.page end
    if not self.send(COMMAND, args) then return false end
    self.sent = { requestId = args.requestId, action = args.action, generation = self.generation, name = args.name }
    self.owner:updateEnabled()
    return true
end

function Page:pump()
    if not self.wanted or self.queryAt or self.badQuery or self.owner.dialog or not self:live() then return end
    if self:sendAction({ action = "status" }) then self.wanted = false end
end

function Page:refresh()
    self.wanted = true
    self:pump()
end

function Page:tick(now)
    if entryText(self.searchEntry) ~= self.querySeen then self:onSearchTyped() end
    if self.queryAt and now - self.queryAt > QUERY_DEBOUNCE_MS then self:applyQuery() end
    self:pump()
end

function Page:resetList(page)
    self.generation = self.generation + 1
    self.page = page
    self.data, self.listError, self.selectedName = nil, nil, nil
    self.timedOut = false
    self.owner.message = nil
    D.close(self)
    self.list:setScrollOffset(0)
    self:layout()
end

function Page:onSearchTyped()
    local value = entryText(self.searchEntry)
    if value == self.querySeen then return end
    self.querySeen, self.queryAt, self.badQuery = value, EC.now(), nil
    self:resetList(1)
end

function Page:applyQuery()
    self:onSearchTyped()
    if not self.queryAt then return end
    self.queryAt = nil
    local raw = string.match(self.querySeen, "^%s*(.-)%s*$")
    if #raw > QUERY_MAX or string.find(raw, "%c") then
        self.badQuery = true
        return
    end
    self.query = raw ~= "" and raw or nil
    self:refresh()
end

function Page:onPage(button)
    local data = self.data
    if not data then return end
    local target = math.max(1, math.min(data.pages, self.page + button.internal))
    if target == self.page then return end
    self:resetList(target)
    self:refresh()
end

local function actionOf(rec)
    if rec.state == "shared" then return "disable" end
    if rec.state == "reserved" then return "release" end
end

function Page:confirm(rec)
    local action = actionOf(rec)
    if not action or self.owner.dialog or not self:canWrite() then return end
    local dlg = self.owner:openDialog("identity", {
        title = getText(T .. "Admin_Id_Detail_Title", rec.name),
        confirm = tr("Admin_Id_" .. action),
        warn = getText(T .. "Admin_Id_Warn_" .. action, rec.name, rec.account or rec.name),
    })
    if dlg then dlg.identityRecord = rec end
end

function Page:restoreRecord(dlg)
    if not self:live() or dlg.submitted then return end
    local name = dlg.identityRecord and dlg.identityRecord.name
    for _, item in ipairs(self.rows) do
        if item.id == name then return self:onRow(item) end
    end
end

function Page:sendDialog(reason, dlg)
    if self.owner.dialog ~= dlg or dlg.submitted or not self:canWrite() then return end
    local rec = dlg.identityRecord
    if not rec or not actionOf(rec) then return end
    local args = { action = actionOf(rec), name = rec.name, confirm = rec.name, account = rec.account, reason = reason }
    if not self:sendAction(args) then return self.owner:dialogError(dlg, tr("Admin_Throttled")) end
    self.sent.dialog = dlg
    dlg.submitted = true
    dlg.message = nil
    self.owner:layoutDialog()
end

-- ----- replies -----

function Page:matchesReply(args)
    local req = self.sent
    return type(args) == "table" and req ~= nil and args.requestId == req.requestId
end

function Page:finishWrite(req, args)
    local body
    if args.error == "write_failed" then
        self.writeFault = true
        body = getText(T .. "Admin_Id_WriteUnconfirmed", req.name)
    elseif args.ok == nil then
        body = getText(T .. "Admin_Id_ResultUnknown", req.name)
    elseif not args.ok then
        body = U.adminErrorText(args.error)
    else
        body = tr("Admin_Src_Saved")
    end
    self.data, self.wanted = nil, true
    if req.dialog and self.owner.dialog == req.dialog then self.owner:closeDialog() end
    self.result = { text = body, error = not args.ok }
    if self:live() then self.owner.message = self.result end
end

function Page:onReply(args)
    if not self:matchesReply(args) then return end
    local req = self.sent
    self.sent = nil
    if type(args.status) == "table" then
        self.status, self.updatedAt, self.timedOut = args.status, EC.now(), false
    end
    if req.action ~= "status" then
        self:finishWrite(req, args)
    elseif req.generation == self.generation then
        self.data, self.listError = nil, args.error
        if args.ok and type(args.items) == "table" then self.page, self.data = args.page, args end
    end
    self:layout()
end

function Page:onTimeout()
    local req = self.sent
    if not req then return end
    self.sent, self.timedOut = nil, true
    self.data = nil
    if req.action ~= "status" then self:finishWrite(req, {}) end
    self:layout()
end

local function label(rec) return tr("Admin_Id_State_" .. rec.state) end

function Page:detailCard(rec)
    local actions = { { id = "back", label = tr("Admin_Tx_Back"), run = function() D.close(self) end } }
    local action = actionOf(rec)
    if action and self.owner:writeAllowed() then
        actions[2] = { id = action, label = tr("Admin_Id_" .. action), style = "primary",
            enabled = function() return self.owner.dialog == nil and self:canWrite() end,
            run = function() self:confirm(rec) end }
    end
    return { sourceIcon = "lock", iconKey = "users", name = rec.name, sub = label(rec),
        rows = { { label = tr("Tab_Wallet"), value = rec.account or "-" } },
        text = action and getText(T .. "Admin_Id_Warn_" .. action, rec.name, rec.account or rec.name) or nil,
        actions = actions }
end

function Page:record(item, update)
    local rec = item.rec
    local title = getText(T .. "Admin_Id_Detail_Title", rec.name)
    local key, card = "identity:" .. rec.name, self:detailCard(rec)
    local body = title .. "\n" .. label(rec) .. "\n" .. tr("Tab_Wallet") .. ": " .. (rec.account or "-")
    if update then D.update(self, key, title, body, card) else D.open(self, key, title, body, nil, card) end
end

function Page:onRow(item)
    if not item or self.owner.dialog or not self:live() or self.rows[item.index] ~= item then return end
    self.selectedName = item.id
    self.list:setSelectedIndex(item.index)
    self.list:scrollToIndex(item.index)
    self:record(item, false)
end

local shares = { 0.34, 0.34, 0.32 }
function Page:columns(inner)
    local titles = { tr("Admin_Id_Col_Login"), tr("Tab_Wallet"), tr("Admin_Cur_Col_State") }
    local avail = math.max(80, inner - PAD)
    local cols, x = {}, PAD
    for i, share in ipairs(shares) do
        local width = math.max(24, math.floor(avail * share))
        cols[i] = { x = x, width = math.max(16, width - 8), title = titles[i] }
        x = x + width
    end
    return cols
end

function Page:rebuildRows()
    local rows, selected = {}, nil
    for i, rec in ipairs(self.data and self.data.items or {}) do
        local item = { id = rec.name, index = i, rec = rec, cells = { rec.name, rec.account or "-", label(rec) },
            tokens = { "text", "textMuted", rec.state == "shared" and "positive" or "warn" } }
        rows[i] = item
        if item.id == self.selectedName then selected = i end
    end
    self.rows = rows
    self.list:setItems(rows)
    self.list:setSelectedIndex(selected)
    if self.selectedName then
        if selected then
            if D.isOpen(self) then self:record(rows[selected], true) end
        else
            self.selectedName = nil
            D.close(self)
        end
    end
end

function Page:listStatus()
    local s = self.status
    if self.badQuery then return "badQuery" end
    if self.timedOut then return "timeout" end
    if s and s.unreadable then return "unreadable" end
    if self.listError then return "failed" end
    if not self.data then return "loading" end
    if #self.rows > 0 then return "rows" end
    return self.query and "noMatch" or "empty"
end

local STATUS_KEYS = { loading = "Admin_Loading", timeout = "Admin_Accounts_Timeout",
    empty = "Admin_Accounts_Empty", noMatch = "Admin_Id_NoMatch", unreadable = "Admin_Id_State_review",
    badQuery = "Admin_Accounts_QueryBad" }

function Page:statusText(state)
    if state == "failed" then return U.adminErrorText(self.listError) end
    if STATUS_KEYS[state] then return tr(STATUS_KEYS[state]) end
end

function Page:summaryText()
    local l = self.data
    if not l then return nil end
    local shown = #(self.rows or {})
    local per = math.max(1, math.floor(tonumber(l.per) or 50))
    local first = shown > 0 and ((self.page - 1) * per + 1) or 0
    local last = shown > 0 and (first + shown - 1) or 0
    return getText(T .. "Admin_Accounts_Summary", tostring(first), tostring(last), tostring(tonumber(l.total) or 0),
        tostring(self.page), tostring(math.max(1, math.floor(tonumber(l.pages) or 1))))
end

function Page:layout()
    local w, h = self.width, self.height
    local visible = self:getIsVisible()
    local ch, eh = chipH(), entryH()
    local g = {}
    self.g = g
    self.titleH = math.max(CARD_TITLE_H, fontH.medium + 8)
    local inner = math.max(80, w - PAD * 2)
    local top, on = self.titleH + 8, visible
    if not on and self.searchEntry:isFocused() then self.searchEntry:unfocus() end
    self.searchEntry:setVisible(on)
    self.searchEntry:setX(PAD); self.searchEntry:setY(top)
    -- the placeholder is the field's only label: room for all of it, up to 40% of the page
    local searchW = math.max(math.min(280, math.floor(w * 0.3)), textWidth(self.searchEntry.placeholder) + 30)
    self.searchEntry:setWidth(math.max(120, math.min(searchW, math.floor(w * 0.4))))
    self.searchEntry:setHeight(eh)
    local nextW = math.min(textWidth(self.nextButton.fullTitle) + 24, math.floor(w * 0.2))
    local prevW = math.min(textWidth(self.prevButton.fullTitle) + 24, math.floor(w * 0.2))
    local chipY = top + math.floor((eh - ch) / 2)
    self.nextButton:setVisible(on)
    self.nextButton:setWidth(nextW); self.nextButton:setHeight(ch)
    self.nextButton:setX(w - PAD - nextW); self.nextButton:setY(chipY)
    U.setButtonTitle(self.nextButton, self.nextButton.fullTitle)
    self.prevButton:setVisible(on)
    self.prevButton:setWidth(prevW); self.prevButton:setHeight(ch)
    self.prevButton:setX(self.nextButton.x - 6 - prevW); self.prevButton:setY(chipY)
    U.setButtonTitle(self.prevButton, self.prevButton.fullTitle)
    g.summaryX = PAD + self.searchEntry.width + PAD
    g.summaryY = top + math.floor((eh - fontH.small) / 2)
    g.summaryW = math.max(0, self.prevButton.x - PAD - g.summaryX)

    local filterY = top + eh + 6
    if g.summaryW < textWidth(getText(T .. "Admin_Accounts_Summary", "1", "50", "999", "1", "20")) then
        g.summaryX, g.summaryW, g.summaryY = PAD, inner, filterY
        filterY = filterY + lineH() + 2
    end
    g.headerY = filterY
    g.headerH = lineH() + 4
    local listY = g.headerY + g.headerH
    local listH = math.max(self.list.rowHeight, h - PAD - listY)
    U.placeList(self.list, visible, PAD, listY, inner, listH)
    self.list.cols = self:columns(inner - GUTTER)
    self:rebuildRows()
    self:updateEnabled()
end

function Page:resize(width, height)
    if self.width ~= width then self:setWidth(width) end
    if self.height ~= height then self:setHeight(height) end
    self:layout()
end

-- Hidden, the page gives up its text focus and its record window; what it read is kept, so coming
-- back finds the same view, condition and page.
function Page:setVisible(visible)
    local was = self:getIsVisible()
    ISPanel.setVisible(self, visible)
    -- P.create hides the page before instantiate built the controls
    if self.list == nil then return end
    if not visible then
        pcall(self.searchEntry.unfocus, self.searchEntry)
        self.selectedName = nil
        D.close(self)
    end
    if was ~= visible then self:layout() end
end

function Page:prerender()
    local w, h = self.width, self.height
    U.theme:fill(self, 0, 0, w, h, "surface", "rect", 1)
    U.card(self, 0, 0, w, h, fitText(tr("Admin_Tab_Identity"), math.max(20, w - PAD * 2), UIFont.Medium), self.titleH)
    if self.g == nil then return end
    local g = self.g
    local summary = self:summaryText()
    if summary then text(self, fitText(summary, g.summaryW), g.summaryX, g.summaryY, "textFaint") end
    local list = self.list
    fill(self, list.x, g.headerY, list.width, g.headerH, "well", "rect")
    local hy = g.headerY + math.floor((g.headerH - fontH.small) / 2)
    for _, col in ipairs(list.cols or {}) do
        text(self, fitText(col.title, col.width), list.x + col.x, hy, "textMuted")
    end
    -- an empty list says why, wrapped rather than cut
    local state = self:listStatus()
    local body = self:statusText(state)
    if body then
        local token = (state == "failed" or state == "timeout" or state == "badQuery" or state == "unreadable") and "errorText" or "textMuted"
        local ty = list.y + 4
        for _, line in ipairs(U.wrapText(body, math.max(40, list.width - PAD * 2), math.max(1, math.floor(list.height / lineH())))) do
            text(self, line, list.x + PAD, ty, token)
            ty = ty + lineH()
        end
    end
end

function Page:render() end

function Page:onMouseDown() return true end
function Page:onMouseUp() return true end
function Page:onRightMouseDown() return true end
function Page:onRightMouseUp() return true end
function Page:onMouseMove() return true end
function Page:onMouseWheel() return true end

-- ----- enable / keyboard -----

function Page:updateEnabled()
    local owner = self.owner
    local modal = owner.dialog ~= nil
    local busy = self.isPending(COMMAND)
    local live = owner:readAllowed() and not modal
        and not (busy and self.sent and self.sent.action ~= "status")
    setEntryEditable(self.searchEntry, live)
    local data = self.data
    local pages = data and data.pages or 1
    self.prevButton:setEnable(live and not busy and self.page > 1)
    self.nextButton:setEnable(live and not busy and self.page < pages)
    self.list.optionsDisabled = not live
end

function Page:keyboardTargets()
    if not self:getIsVisible() then return {} end
    local out = {
        { kind = "entry", label = self.searchEntry.placeholder, control = self.searchEntry._entry, frame = self.searchEntry },
        { kind = "group", label = tr("Filter_PageNav"), controls = { self.prevButton, self.nextButton } },
    }
    local caption = tr("Admin_Tab_Identity")
    local summary = self:summaryText() or self:statusText(self:listStatus())
    if summary ~= nil then caption = caption .. "  " .. summary end
    out[#out + 1] = { kind = "list", label = caption, control = self.list }
    return out
end
function Page:clear()
    self.status, self.result, self.updatedAt = nil, nil, nil
    self.sent, self.wanted = nil, nil
    self.writeFault, self.timedOut = nil, false
    self.query, self.querySeen = nil, ""
    self.queryAt, self.badQuery = nil, nil
    U.setEntryText(self.searchEntry, "")
    self:resetList(1)
end

function Page:dispose()
    self:clear()
    pcall(self.searchEntry.unfocus, self.searchEntry)
end

function P.create(owner, send, isPending, newRequestId)
    local o = ISPanel:new(0, 0, 600, 400)
    setmetatable(o, Page)
    o.background = false
    o.owner = owner
    o.send, o.isPending, o.newRequestId = send, isPending, newRequestId
    o.generation = 0
    o.page = 1
    o.querySeen = ""
    o.timedOut = false
    o:initialise()
    o:instantiate()
    o:setVisible(false)
    return o
end

return P
