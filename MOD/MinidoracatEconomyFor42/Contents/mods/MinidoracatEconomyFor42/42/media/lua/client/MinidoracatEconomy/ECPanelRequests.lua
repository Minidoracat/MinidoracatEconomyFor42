-- MinidoracatEconomyFor42 - the player's listing requests (client). Adds one namespace:
-- C.PanelRequests.
--
-- One modal dialog of the Economy Center (Panel.requestsDialog), in two modes:
--   item   one backpack item the whitelist blocks, picked, dragged or right-clicked into the
--          market / auction picker: its newest case, "request" / "support" / "withdraw" /
--          "mark read", and the way back to the picker
--   board  every case of the server by tab (pending / allowed / denied / my requests), sort and
--          page, 20 rows a page (listing.requests)
-- The server is the only judge (ECListingActions): this side shows its counts and sends one
-- command at a time. Reads and writes are the same command, so they share the client's one slot
-- (C.listingReady: one in flight, the next 650 ms after the answer, since the server drops a
-- second one inside its 500 ms window without a reply); the reply is matched on its requestId and
-- a late one dropped before it touches anything. Rows carry counts only, never a player's name.
-- After the server stops taking requests (or switches review off, when those items list
-- directly), a player who still has a result, a request or a support sees "my requests" only:
-- read, mark read, withdraw a support; nothing new.

require "ISUI/ISPanel"
if not MinidoracatEconomy or not MinidoracatEconomy.Client or not MinidoracatEconomy.Client.UI then
    require "MinidoracatEconomy/ECWidgets"
end
require "MinidoracatEconomy/ECKeyboard"
require "MinidoracatEconomy/ECPanelWidgets"

local EC = MinidoracatEconomy
local C = EC.Client
local U = C.UI
local W = C.PanelWidgets
local Keys = C.Keyboard

local M = {}
C.PanelRequests = M

local PAD, CHIP_H, T = U.PAD, U.CHIP_H, U.T
local fontH = U.fontH
local Button = U.Button
local fill, border, text, textWidth, fitText, textRight = U.fill, U.border, U.text, U.textWidth, U.fitText, U.textRight
local ITEM_ICON = W.ITEM_ICON
-- the server's own limits (ECListingRequests R.create / R.support): shown here, enforced there
local OWNER_MAX, SUPPORT_MAX = 5, 20
local TABS = { "pending", "allowed", "denied", "mine" }
local SORTS = { "old", "many", "new" }

local function tr(key, ...) return getText(T .. key, ...) end
local function int(v) return math.floor(tonumber(v) or 0) end

-- Why nothing new can be asked: review switched off (the items list directly), else requests off.
local function closedText()
    return tr(C.listingExempt() and "Request_ApprovalOff" or "Request_Error_disabled")
end

-- The server's refusal in words: the request's own codes first, then the market's (terminal,
-- frozen account, a whitelist rule, an item state), then the plain failure.
function M.errorText(args)
    local code = tostring(args and args.error or "unknown")
    if code == "disabled" then return closedText() end
    return getTextOrNull(T .. "Request_Error_" .. code) or W.marketError(args) or tr("Request_Error_unknown")
end

-- A deny reason (policy / supply / compatibility) or a rule code of a blocked case.
local function reasonText(reason)
    if type(reason) ~= "string" or reason == "" then return tr("Request_Reason_unknown") end
    return getTextOrNull(T .. "Request_Reason_" .. reason) or W.marketError({ error = reason })
end

-- One board row, built once per reply.
local function caseRow(c)
    local line2 = tr("Request_Status_" .. tostring(c.status))
    if type(c.category) == "string" and c.category ~= "" then
        line2 = tr("Request_Join", U.itemCategoryText(c.category), line2)
    end
    return { case = c, id = c.id, name = C.itemLabel(c.fullType), texture = U.itemTexture(c.fullType),
        newTag = c.unread == true and tr("Request_Tag_new") or nil, line2 = line2,
        people = tr("Request_People", tostring(int(c.supporters))),
        mineText = c.mine and getTextOrNull(T .. "Request_Mine_" .. tostring(c.mine)) or nil }
end

local Cell = ISPanel:derive("MinidoracatEconomyRequestCell")
M.Cell = Cell

function Cell:render()
    local e = self.entry
    if not e then return end
    local h, w = self.height, self.width
    U.framework.Table.rowBackground(self)
    local half = math.floor(h / 2)
    local y1, y2 = half - fontH.small - 2, half + 2
    W.drawIcon(self, e.texture, PAD, math.floor((h - ITEM_ICON) / 2), ITEM_ICON)
    local x = PAD + ITEM_ICON + PAD
    local right = w - PAD - 12          -- the scroll track
    local rightW = math.max(textWidth(e.people), e.mineText and textWidth(e.mineText) or 0)
    local nameW = math.max(20, right - rightW - PAD - x)
    local name = fitText(e.name, nameW)
    text(self, name, x, y1, "text")
    if e.newTag then
        local tx = x + textWidth(name) + 8
        if tx + textWidth(e.newTag) <= x + nameW then text(self, e.newTag, tx, y1, "accent") end
    end
    text(self, fitText(e.line2, nameW), x, y2, "textFaint")
    textRight(self, e.people, right, e.mineText and y1 or math.floor((h - fontH.small) / 2), "accent")
    if e.mineText then textRight(self, e.mineText, right, y2, "textMuted") end
end

-- ---------- the dialog ----------

local Dialog = ISPanel:derive("MinidoracatEconomyRequestsDialog")
M.Dialog = Dialog

local function chip(owner, key, onClick, ...)
    local style = ...
    local title = tr(key)
    local b = Button.create(0, 0, textWidth(title) + 22, CHIP_H, title, owner, onClick, style or "chip")
    b.fullTitle = title
    owner:addChild(b)
    return b
end

local function retitle(b, title, maxW)
    if b.fullTitle ~= title then
        b.fullTitle = title
        b:setWidth(math.min(maxW or 400, textWidth(title) + 22))
        U.setButtonTitle(b, title)
    end
end

function Dialog:createChildren()
    local items = {}
    for i, id in ipairs(TABS) do items[i] = { id = id, label = tr("Request_Tab_" .. id, "0") } end
    self.tabs = W.modeTabs(self, items, self.tab, function(dlg, id) dlg:onTab(id) end)
    local sorts = {}
    for i, id in ipairs(SORTS) do sorts[i] = { id = id, label = tr("Request_Sort_" .. id) } end
    self.sortTabs = W.modeTabs(self, sorts, self.sort, function(dlg, id) dlg:onSort(id) end)
    self.resultsButton = chip(self, "Request_ViewResults", Dialog.onResults, "primary")
    local list = U.newTable(Cell, W.itemRowHeight())
    list.onSelect = function(_, row) self:pick(row) end
    list.onHighlight = function(_, row) self:pick(row) end
    self:addChild(list)
    self.list = list
    self.reader = U.newReader(self, 200, 80)
    self.prevButton = chip(self, "Market_Prev", Dialog.onPage)
    self.prevButton.internal = -1
    self.nextButton = chip(self, "Market_Next", Dialog.onPage)
    self.nextButton.internal = 1
    self.createButton = chip(self, "Request_Support", Dialog.onAction, "primary")
    self.createButton.internal = "create"
    self.supportButton = chip(self, "Request_Support", Dialog.onAction, "primary")
    self.supportButton.internal = "support"
    self.undoButton = chip(self, "Request_Undo", Dialog.onAction)
    self.undoButton.internal = "undo"
    self.seenButton = chip(self, "Request_Seen", Dialog.onAction)
    self.seenButton.internal = "seen"
    self.actionButtons = { self.createButton, self.supportButton, self.undoButton, self.seenButton }
    self.backButton = chip(self, "Request_Back", Dialog.onBack)
    self.allButton = chip(self, "Request_ViewAll", Dialog.onBoard)
    self.allButton.internal = "pending"
    self.mineButton = chip(self, "Request_ViewMine", Dialog.onBoard)
    self.mineButton.internal = "mine"
    self.bagButton = chip(self, "Request_FromBag", Dialog.onFromBag)
    self.closeButton = chip(self, "Request_Close", Dialog.onClose)
    self.footButtons = { self.backButton, self.allButton, self.mineButton, self.bagButton, self.closeButton }
end

-- The case the detail and the action buttons are about.
function Dialog:current()
    if self.mode == "item" then return self.case end
    return self.selected
end

-- Which list the next answer must describe; an answer to another one is not applied.
function Dialog:viewKey()
    if self.mode == "item" then return "item:" .. tostring(self.fullType) end
    return self.tab .. ":" .. self.sort .. ":" .. tostring(self.page)
end

-- The command slot is the client's (C.listingReady: one in flight for the login, paced after its
-- answer), so a dialog opened right after another one closed waits for the command that one sent.
function Dialog:ready()
    return self.pending == nil and C.listingReady()
end

-- The list the server sends back with every answer, writes included: an item's newest case
-- whatever its state (0 or 1 row), or the board's tab, sort and page.
function Dialog:query(args)
    if self.mode == "item" then
        args.tab, args.fullType = "latest", self.fullType
    else
        args.tab, args.sort, args.page = self.tab, self.sort, self.page
    end
    return args
end

-- false when the slot was taken after all (nothing went out).
function Dialog:send(args)
    args.requestId = C.newRequestId()
    if not C.listingRequest(args, false) then return false end
    self.pending = { requestId = args.requestId, action = args.action or "list", view = self:viewKey() }
    return true
end

function Dialog:read()
    if self:send(self:query({ action = "list" })) then self.readDue = nil end
end

-- Per frame: a command the slot gave up on (no answer in time, or the account changed under it)
-- is let go, and an owed read goes out once the slot is free.
function Dialog:pump()
    local ready = C.listingReady()      -- this also frees a slot whose answer never came
    local sent = self.pending
    if sent and not C.listingInFlight(sent.requestId) then
        self.pending = nil
        if sent.action == "list" then
            -- one more read after a lost one; a second loss waits for the player or a change
            self.readFails = (self.readFails or 0) + 1
            self.message, self.messageToken = tr("Request_Error_read_failed"), "errorText"
            if self.readFails < 2 then self.readDue = true end
        else
            -- the write may have landed: what the server holds now is read, never sent again
            self.message, self.messageToken = tr("Request_Error_timeout"), "errorText"
            self.readDue = true
        end
    end
    if self.readDue and ready and self.pending == nil then self:read() end
end

function Dialog:onReply(args)
    local sent = self.pending
    if sent == nil or args.requestId ~= sent.requestId then return end
    self.pending, self.readFails = nil, nil
    local write = sent.action ~= "list"
    if args.ok == false or args.error ~= nil then
        self.message, self.messageToken = M.errorText(args), "errorText"
        if args.error == "case_stale" or args.error == "whitelist_stale" then self.readDue = true end
    elseif write then
        -- the picker's rows carry the case too: the way back (Panel:reopenPicker) reads them again
        self.message, self.messageToken = tr("Request_Done_" .. sent.action), "accent"
    elseif self.messageToken == "errorText" then
        self.message = nil
    end
    if type(args.items) ~= "table" then return end
    if sent.view ~= self:viewKey() then
        self.readDue = true          -- answered for a tab / sort / page the player has left
        return
    end
    self:apply(args)
end

function Dialog:apply(args)
    self.reply = args
    self.items = args.items
    local counts = type(args.counts) == "table" and args.counts or {}
    for _, id in ipairs(TABS) do
        self.tabs:setItemLabel(id, tr("Request_Tab_" .. id, tostring(int(counts[id]))))
    end
    self.page = math.max(1, int(args.page))
    self.pages = math.max(1, int(args.pages))
    if self.mode == "item" then
        -- the item's newest case, or none at all
        local c = args.items[1]
        self.case = (type(c) == "table" and c.fullType == self.fullType) and c or nil
    else
        local rows = {}
        for i, c in ipairs(args.items) do rows[i] = caseRow(c) end
        self.rows = rows
        self.list:setItems(rows)
        local keep = self.selected and self.selected.id
        local at = nil
        for i, r in ipairs(rows) do
            if keep ~= nil and r.id == keep then at = i; break end
        end
        if self.focusUnread then
            self.focusUnread = nil
            for i, r in ipairs(rows) do
                if r.case.unread == true then at = i; break end
            end
        end
        self.selected = at and rows[at].case or nil
        if at then
            self.list:setSelectedIndex(at)
            self.list:scrollToIndex(at)
        end
    end
    self:refreshDetail()
end

function Dialog:pick(row)
    if self.mode ~= "board" or type(row) ~= "table" then return end
    if self.selected == row.case then return end
    self.selected = row.case
    self:refreshDetail()
end

-- Every line of the case in the reader, and which of the four actions the case offers.
function Dialog:refreshDetail()
    local c = self:current()
    local info = C.listingInfo or {}
    local cand = self.mode == "item" and self.cand or nil
    local status = c and c.status or (self.mode == "item" and "none" or nil)
    local lines = {}
    local can = self.can or {}
    self.can = can
    can.create, can.support, can.undo, can.seen = false, false, false, false
    local offset = self.panel.offsetMin
    if status == nil then
        lines[1] = tr("Request_PickHint")
    else
        local fullType = c and c.fullType or self.fullType
        local name = C.itemLabel(fullType)
        lines[#lines + 1] = name
        local head = tr("Request_Status_" .. status)
        if c then
            head = tr("Request_Join", head, tr(status == "pending" and "Request_Supporters" or "Request_SupportersClosed",
                tostring(int(c.supporters))))
        end
        lines[#lines + 1] = head
        local pending = status == "pending"
        if c and c.mine and pending then
            lines[#lines + 1] = tr(c.mine == "owner" and "Request_OwnerNote" or "Request_SupportNote")
        elseif c and c.mine then
            lines[#lines + 1] = tr("Request_Mine_" .. tostring(c.mine))
        end
        local cooling = status == "denied" and type(c.retryAt) == "number" and c.retryAt > EC.now()
        -- A held item (cand) is judged by what the server says of it now (cand.requestable,
        -- requestReason); a closed case is its history only. Without one, the case's own notes.
        if status == "none" then
            lines[#lines + 1] = tr("Request_NoneNote")
        elseif status == "allowed" and not cand then
            lines[#lines + 1] = tr("Request_AllowedNote")
        elseif status == "denied" then
            lines[#lines + 1] = tr("Request_Reason", reasonText(c.reason))
            if type(c.retryAt) == "number" then lines[#lines + 1] = tr("Request_RetryAt", U.stampText(c.retryAt, offset)) end
            if c.openNow and not cand then lines[#lines + 1] = tr("Request_OpenNow") end
        elseif status == "blocked" and not cand then
            lines[#lines + 1] = tr("Request_BlockedNote")
            if c.reason then lines[#lines + 1] = tr("Request_Reason", reasonText(c.reason)) end
        end
        -- new requests and support only while the server takes them; a support is withdrawn and a
        -- result read after it stopped too. A new case only from a held item the server calls
        -- requestable now, never over a pending case or a denial still cooling down.
        local open = C.listingOpen()
        can.create = open and cand ~= nil and cand.requestable == true and not pending and not cooling
        can.support = open and c ~= nil and pending and c.mine == nil
        can.undo = c ~= nil and pending and c.mine == "support"
        can.seen = c ~= nil and c.unread == true
        if cand and not pending and not cooling and not can.create then
            -- why this held item cannot be asked for now
            local why = cand.requestReason
            lines[#lines + 1] = (not open and closedText()) or (why == "blocked" and tr("Request_BlockedNote"))
                or M.errorText({ error = why or "not_eligible" })
        end
        if can.create then
            lines[#lines + 1] = tr("Request_CreateNote")
            if int(info.mineCount) >= OWNER_MAX then lines[#lines + 1] = tr("Request_OwnerFull") end
        end
        if can.support and int(info.supportCount) >= SUPPORT_MAX then lines[#lines + 1] = tr("Request_SupportFull") end
        local cat = (c and c.category) or (cand and cand.category)
        if type(cat) == "string" and cat ~= "" then
            lines[#lines + 1] = W.detailLine("Market_Category", U.itemCategoryText(cat))
        end
        if c and type(c.requestedAt) == "number" then
            lines[#lines + 1] = tr("Request_RequestedAt", U.stampText(c.requestedAt, offset))
        end
        if c and type(c.closedAt) == "number" then
            lines[#lines + 1] = tr("Request_ClosedAt", U.stampText(c.closedAt, offset))
        end
        lines[#lines + 1] = tostring(fullType)
        retitle(self.createButton, tr("Request_Create", name), 360)
    end
    self.lines = lines
    self.panel:layoutDialog(self)
    Keys.invalidate(self.panel)
end

function Dialog:act(action)
    if not self:ready() or not self.can or not self.can[action] then return end
    local args = { action = action }
    if action == "create" then
        local cand = self.cand
        args.itemId, args.fullType = cand.itemId, cand.item
    else
        args.id = self:current().id
    end
    self:query(args)
    if self:send(args) then self.message, self.messageToken = tr("Request_Waiting"), "textMuted" end
end

function Dialog:onAction(button) self:act(button.internal) end

-- ---------- view changes (a click, a key or a scenario) ----------

function Dialog:reload()
    self.selected = nil
    self.rows = {}
    self.list:setItems(self.rows)
    self.readDue = true
    self:refreshDetail()
end

function Dialog:onTab(id)
    self.tabs:setSelected(id, true)
    if self.mode == "board" and self.tab == id then return end
    self.tab, self.page = id, 1
    self:reload()
end

function Dialog:onSort(id)
    self.sortTabs:setSelected(id, true)
    if self.sort == id then return end
    self.sort, self.page = id, 1
    self:reload()
end

function Dialog:onPage(button)
    local delta = type(button) == "table" and button.internal or button
    local page = self.page + (tonumber(delta) or 0)
    if page < 1 or page > (self.pages or 1) then return end
    self.page = page
    self:reload()
end

function Dialog:select(i)
    local row = self.rows and self.rows[i]
    if not row then return end
    self.list:setSelectedIndex(i)
    self:pick(row)
end

-- To the board, on `tab` (my requests: the first unread result picked).
function Dialog:toBoard(tab)
    self.mode = "board"
    self.tab, self.page = (not C.listingOpen() and "mine") or tab or "pending", 1
    self.focusUnread = self.tab == "mine"
    self.tabs:setSelected(self.tab, true)
    self:reload()
    Keys.focusControl(self.list, Keys.isKeyboardFocused(Keys.focused()))
end

function Dialog:onBoard(button) self:toBoard(button.internal) end
function Dialog:onResults() self:toBoard("mine") end
function Dialog:onBack() self.panel:closeRequests(true) end
function Dialog:onClose() self.panel:closeRequests(false) end
function Dialog:onFromBag() self.panel:requestFromBag() end

-- Escape walks back out: to the picker it came from, else shut.
function Dialog:onEscape()
    self.panel:closeRequests(self.mode == "item" and self.fromPicker)
end

function Dialog:keyboardTargets()
    local out = {}
    local board = self.mode == "board"
    if board then
        out[#out + 1] = { kind = "button", control = self.tabs, label = tr("Request_Kb_Tabs") }
        out[#out + 1] = { kind = "button", control = self.resultsButton, label = self.resultsButton.fullTitle }
        out[#out + 1] = { kind = "button", control = self.sortTabs, label = tr("Request_Kb_Sort") }
        out[#out + 1] = { kind = "list", control = self.list, label = tr("Request_Kb_List") }
        out[#out + 1] = { kind = "group", controls = { self.prevButton, self.nextButton }, label = tr("Request_Kb_Pager") }
    end
    out[#out + 1] = { kind = "scroll", control = self.reader, focusable = false, label = tr("Request_Kb_Detail") }
    out[#out + 1] = { kind = "group", controls = self.actionButtons, label = tr("Request_Kb_Actions") }
    out[#out + 1] = { kind = "group", controls = self.footButtons, label = tr("Request_Kb_Footer") }
    return out
end

-- ---------- layout and paint ----------

-- A row of visible buttons right-aligned at `right`, wrapping leftwards; returns the y under it.
local function placeRow(buttons, left, right, y)
    local x, h = right, CHIP_H
    for i = #buttons, 1, -1 do
        local b = buttons[i]
        if b:getIsVisible() then
            if x < right and x - b.width < left then x = right; y = y + h + 4 end
            x = x - b.width
            b:setX(x); b:setY(y)
            x = x - 6
            h = b.height
        end
    end
    return y + h
end

function Dialog:layoutInside(maxW, maxH)
    local board = self.mode == "board"
    local open = C.listingOpen()
    local info = C.listingInfo or {}
    local can = self.can or {}
    -- closed: "my requests" is the only tab left, so neither the tabs nor the jump to it show
    self.tabs:setVisible(board and open)
    self.sortTabs:setVisible(board)
    self.resultsButton:setVisible(board and open and int(info.unread) > 0)
    self.list:setVisible(board)
    self.prevButton:setVisible(board)
    self.nextButton:setVisible(board)
    self.createButton:setVisible(can.create == true)
    self.supportButton:setVisible(can.support == true)
    self.undoButton:setVisible(can.undo == true)
    self.seenButton:setVisible(can.seen == true)
    self.backButton:setVisible(not board and self.fromPicker == true)
    self.allButton:setVisible(not board and open)
    self.mineButton:setVisible(not board and C.listingVisible())
    self.bagButton:setVisible(board and open)
    local footW = PAD
    for _, b in ipairs(self.footButtons) do
        if b:getIsVisible() then footW = footW + b.width + 6 end
    end
    local w = math.min(maxW, math.max(board and 760 or 520, footW + PAD))
    local line = fontH.small + 8
    local y = PAD
    self.titleY = y
    local headH = math.max(fontH.medium, board and 0 or ITEM_ICON)
    self.headH = headH
    y = y + headH + PAD
    if board then
        self.tabs:setX(PAD); self.tabs:setY(y)
        self.resultsButton:setX(w - PAD - self.resultsButton.width); self.resultsButton:setY(y)
        y = y + self.tabs.height + 6
        self.sortTabs:setX(PAD); self.sortTabs:setY(y)
        self.noteX, self.noteY = PAD + self.sortTabs.width + PAD, y + math.floor((self.sortTabs.height - fontH.small) / 2)
        y = y + self.sortTabs.height + 6
    end
    -- the tail: message line, footnote line, footer buttons
    local tail = line + line + CHIP_H + PAD * 2
    local lines = self.lines or {}
    local reader = self.reader
    if board then
        local bodyH = math.max(140, maxH - y - tail - (CHIP_H + 6))
        -- list and detail side by side when there is room, else the detail under the list
        local side = w >= 640
        local listW = side and math.floor((w - PAD * 3) * 0.55) or (w - PAD * 2)
        local listH = side and bodyH or math.floor(bodyH * 0.5)
        local list = self.list
        list:setX(PAD); list:setY(y)
        if list.width ~= listW or list.height ~= listH then list:resize(listW, listH) end
        local rx = side and (PAD + listW + PAD) or PAD
        local ry = side and y or (y + listH + 6)
        local actY = y + bodyH - CHIP_H
        local actTop = placeRow(self.actionButtons, rx, w - PAD, actY) - actY
        reader:setX(rx); reader:setY(ry)
        reader:setWidth(w - PAD - rx)
        reader:setHeight(math.max(fontH.small + 12, y + bodyH - actTop - 6 - ry))
        -- a wrap below shifts the row up rather than past the list
        if actTop > CHIP_H then placeRow(self.actionButtons, rx, w - PAD, y + bodyH - actTop) end
        y = y + bodyH + 6
        self.pagerY = y
        local px = PAD + textWidth(getText(T .. "Market_Page", "99", "99")) + PAD
        self.prevButton:setX(px); self.prevButton:setY(y)
        self.nextButton:setX(px + self.prevButton.width + 6); self.nextButton:setY(y)
        y = y + CHIP_H + 6
    else
        local boxW = w - PAD * 2
        local room = math.max(fontH.small + 12, maxH - y - tail - (CHIP_H + 6) * 2)
        reader:setX(PAD); reader:setY(y); reader:setWidth(boxW)
        reader:setHeight(math.max(fontH.small + 12, math.min(W.readerHeight(lines, boxW), room)))
        y = y + reader.height + 6
        y = placeRow(self.actionButtons, PAD, w - PAD, y) + 6
    end
    U.setWrappedText(reader, table.concat(lines, "\n"), reader.width)
    self.messageY = y; y = y + line
    self.footY = y; y = y + line
    y = placeRow(self.footButtons, PAD, w - PAD, y)
    self:setWidth(w)
    self:setHeight(y + PAD)
end

function Dialog:prerender()
    -- the server opened or stopped requests under the dialog: its actions follow at once
    local open = C.listingOpen()
    if open ~= self.wasOpen then
        self.wasOpen = open
        if self.mode == "board" and not open and self.tab ~= "mine" then self:onTab("mine") else self:refreshDetail() end
    end
    self:pump()
    local w, h = self.width, self.height
    local board = self.mode == "board"
    local info = C.listingInfo or {}
    fill(self, 0, 0, w, h, "surface")
    border(self, 0, 0, w, h, "accent")
    local quota = tr("Request_Quota", tostring(int(info.mineCount)), tostring(OWNER_MAX),
        tostring(int(info.supportCount)), tostring(SUPPORT_MAX))
    local tx = PAD
    if not board then
        local cand = self.cand
        W.drawIcon(self, cand and cand.texture or U.itemTexture(self.fullType), PAD, self.titleY, ITEM_ICON)
        tx = PAD + ITEM_ICON + PAD
    end
    local ty = self.titleY + math.floor((self.headH - fontH.medium) / 2)
    textRight(self, quota, w - PAD, ty + math.floor((fontH.medium - fontH.small) / 2), "textMuted")
    text(self, fitText(tr(board and "Request_Title" or "Request_ItemTitle"), w - tx - textWidth(quota) - PAD * 2, UIFont.Medium),
        tx, ty, "text", UIFont.Medium)
    local ready = self:ready()
    if board then
        text(self, fitText(tr("Request_PublicNote"), w - self.noteX - PAD), self.noteX, self.noteY, "textMuted")
        if int(info.unread) > 0 then
            local news = tr("Request_NewResults", tostring(int(info.unread)))
            textRight(self, news, self.resultsButton.x - 8,
                self.resultsButton.y + math.floor((CHIP_H - fontH.small) / 2), "accent")
        end
        local list = self.list
        if not self.rows or #self.rows == 0 then
            text(self, tr(self.pending and "Request_Loading" or "Request_Empty"), list.x + PAD, list.y + 6, "textMuted")
        end
        text(self, getText(T .. "Market_Page", tostring(self.page), tostring(self.pages or 1)), PAD,
            self.pagerY + math.floor((CHIP_H - fontH.small) / 2), "textMuted")
        self.prevButton:setEnable(ready and self.page > 1)
        self.nextButton:setEnable(ready and self.page < (self.pages or 1))
    end
    for _, b in ipairs(self.actionButtons) do b:setEnable(ready) end
    if int(info.mineCount) >= OWNER_MAX then self.createButton:setEnable(false) end
    if int(info.supportCount) >= SUPPORT_MAX then self.supportButton:setEnable(false) end
    if self.message then
        text(self, fitText((string.gsub(self.message, "%s*\n%s*", " ")), w - PAD * 2), PAD, self.messageY,
            self.messageToken or "textMuted")
    end
    local foot = (not open and closedText()) or tr(board and "Request_BoardFooter" or "Request_PickerFooter")
    text(self, fitText(foot, w - PAD * 2), PAD, self.footY + 4, "textFaint")
end

function Dialog:render() end
function Dialog:onMouseDown() return true end
function Dialog:onMouseUp() return true end
function Dialog:onMouseMove() return true end

-- ---------- the window's entry points ----------

-- opts: { cand = backpack row (item mode), fullType = an item type (item mode, nothing to create
-- from), tab = board tab, fromPicker, forAuction, keyboard (the opening was by keyboard /
-- controller), returnFocus } (Panel:openRequests fills the last two).
function M.open(panel, opts)
    local keyboard = opts.keyboard == true
    local dlg = ISPanel:new(0, 0, 520, 300)
    setmetatable(dlg, Dialog)
    dlg.background = false
    dlg.panel = panel
    local cand = opts.cand
    dlg.fullType = cand and cand.item or opts.fullType
    dlg.mode = dlg.fullType and "item" or "board"
    dlg.cand = cand
    dlg.case = cand and cand.application or nil
    dlg.fromPicker = opts.fromPicker == true
    dlg.forAuction = opts.forAuction == true
    local unread = int(C.listingInfo and C.listingInfo.unread)
    dlg.wasOpen = C.listingOpen()
    dlg.tab = (not dlg.wasOpen and "mine") or opts.tab or (unread > 0 and "mine" or "pending")
    dlg.focusUnread = dlg.mode == "board" and dlg.tab == "mine"
    dlg.sort, dlg.page, dlg.pages = "old", 1, 1
    dlg.rows = {}
    dlg.returnFocus = opts.returnFocus
    dlg:initialise()
    panel:addChild(dlg)
    panel.requestsDialog = dlg
    panel:closeCombos()
    panel:updateModalGuard()
    -- both read at once: an item shows the case the picker brought until its newest one lands
    dlg.readDue = true
    dlg:refreshDetail()
    Keys.focusControl(dlg.mode == "board" and dlg.list or dlg.closeButton, keyboard)
    return dlg
end

function M.close(panel)
    local dlg = panel.requestsDialog
    if not dlg then return nil end
    panel.requestsDialog = nil
    dlg:setVisible(false)
    panel:removeChild(dlg)
    Keys.invalidate(panel)
    panel:updateModalGuard()
    return dlg
end

return M
