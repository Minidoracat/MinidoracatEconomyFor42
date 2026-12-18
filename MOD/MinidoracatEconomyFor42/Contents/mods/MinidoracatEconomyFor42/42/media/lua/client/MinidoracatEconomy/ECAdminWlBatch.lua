-- MinidoracatEconomyFor42 -- the whitelist page's category batch (client). Adds exactly one
-- namespace: C.AdminWlBatch.
--
--   C.AdminWlBatch.create(wl)
--       an initialised full-page overlay child of the whitelist page `wl`, NOT added and hidden
--       until wl opens it. It never keeps its own copy of the file: every row is derived from
--       wl.sets (what is open), wl.batchInfo (what the server lets a batch open, and what it holds
--       back) and wl.ruleRev, all three replaced by every admin.whitelist reply.
--
-- Two steps, nothing written before the second: pick (filter, search, select-all across every
-- page of the filter, single picks), then a preview that states the counts before and after and
-- how many picks sit on other pages. Opening takes only the categories the server listed as
-- eligible (a held one -- weapon parts, or a scan that could not read every script -- is switched
-- one at a time on the page itself); closing takes any category that is open. The request is
-- exactly {action, categories, allowed, ruleRev} (+ the requestId the controller stamps), sent
-- through wl:send, so the controller's one admin.whitelist slot carries it.

require "ISUI/ISPanel"
require "MinidoracatEconomy/ECWidgets"

local EC = MinidoracatEconomy
local C = EC.Client
local U = C.UI

local P = {}
C.AdminWlBatch = P

local PAD, T = U.PAD, U.T
local CARD_TITLE_H = U.CARD_TITLE_H
local fontH = U.fontH
local fill, text = U.fill, U.text
local textWidth, fitText = U.textWidth, U.fitText
local Button = U.Button

local PAGE_ROWS = 200
local FILTERS = { "all", "no", "yes" }
local FILTER_KEY = { all = "RequestAdmin_FilterAll", no = "RequestAdmin_FilterNo", yes = "RequestAdmin_FilterYes" }

local function tr(key) return getText(T .. key) end
local function lineH() return fontH.small + 6 end
local function entryH() return math.max(26, fontH.small + 12) end
local function chipH() return math.max(24, fontH.small + 6) end

local Cell = ISPanel:derive("MinidoracatEconomyAdminWlBatchCell")

function Cell:render()
    local e = self.entry
    if not e then return end
    if self.list:isSelected(self.index) then fill(self, 0, 0, self.width, self.height, "selected", "rect")
    elseif self.index % 2 == 0 then fill(self, 0, 0, self.width, self.height, "card", "rect") end
    if e.boxX then C.AdminWhitelist.paintCheck(self, e.boxX, e.boxY, e.boxSize, e.picked, false) end
    text(self, e.nameText, e.nameX, e.line1Y, "text")
    text(self, e.metaText, e.nameX, e.line2Y, e.held and "warn" or "textFaint")
    text(self, e.stateText, e.stateX, e.stateY, e.picked and "accent" or (e.pickable and "textMuted" or "textFaint"))
end

local Batch = ISPanel:derive("MinidoracatEconomyAdminWlBatch")

function Batch:createChildren()
    local function chip(label, handler, internal, ...)
        local style = ...
        local b = Button.create(0, 0, textWidth(label) + 20, 22, label, self, handler, style or "chip")
        b.internal = internal
        self:addChild(b)
        return b
    end
    self.modeButtons = { chip(tr("RequestAdmin_ModeAllow"), Batch.onMode, "allow"),
        chip(tr("RequestAdmin_ModeClose"), Batch.onMode, "close") }
    self.closeButton = chip(tr("Admin_Cancel"), Batch.close, "close")
    self.topButtons = { self.modeButtons[1], self.modeButtons[2], self.closeButton }
    self.filterButtons = {}
    for _, f in ipairs(FILTERS) do
        self.filterButtons[#self.filterButtons + 1] = chip(getText(T .. FILTER_KEY[f], "0"), Batch.onFilter, f)
    end
    self.searchEntry = U.newEntry(240, entryH(), { maxLen = 64, clear = true, placeholder = tr("Admin_Wl_CatSearch") })
    self:addChild(self.searchEntry)
    self.selectAllButton = chip(getText(T .. "RequestAdmin_SelectAllOpen", "0"), Batch.selectAll, "all")
    self.clearButton = chip(tr("RequestAdmin_ClearPicks"), Batch.clearPicks, "clear")
    self.pickButtons = { self.selectAllButton, self.clearButton }

    self.list = U.newTable(Cell, lineH() * 2 + 10)
    self.list.onSelect = function(_, item) if item then self:togglePick(item.cat) end end
    self.list.onFocusKey = function(list, key)
        if key ~= Keyboard.KEY_SPACE then return false end
        local index = list:getSelectedIndex()
        local item = type(index) == "number" and list.items[index] or nil
        if item then self:togglePick(item.cat) end
        return true
    end
    self:addChild(self.list)
    self.prevButton = chip(tr("Market_Prev"), Batch.onPage, -1)
    self.nextButton = chip(tr("Market_Next"), Batch.onPage, 1)
    self.previewButton = chip(getText(T .. "RequestAdmin_PreviewOpen", "0"), Batch.openPreview, "preview", "primary")
    self.footButtons = { self.prevButton, self.nextButton, self.previewButton }

    self.previewList = U.newTable(Cell, lineH() + 8)
    self.previewList.onSelect = function() end
    self:addChild(self.previewList)
    self.backButton = chip(tr("RequestAdmin_BackAdjust"), Batch.back, "back")
    self.applyButton = chip(getText(T .. "RequestAdmin_ApplyOpen", "0"), Batch.apply, "apply", "primary")
    self.previewButtons = { self.backButton, self.applyButton }
    self:layout()
end

-- ----- the model (rebuilt from wl on every change) -----

-- Every category this panel can name: the eligible ones, the held ones and every open one (a
-- category only the file still carries can be closed). Labels are vanilla's, a shared label
-- carries its id.
function Batch:model()
    local wl = self.wl
    local info = type(wl.batchInfo) == "table" and wl.batchInfo or {}
    local open = wl.sets and wl.sets.categories or {}
    local eligible, held, all = {}, {}, {}
    for _, cat in ipairs(type(info.categories) == "table" and info.categories or {}) do
        if type(cat) == "string" then eligible[cat] = true; all[cat] = true end
    end
    for _, h in ipairs(type(info.held) == "table" and info.held or {}) do
        if type(h) == "table" and type(h.category) == "string" then
            held[h.category] = h.reason or "unknown"
            all[h.category] = true
        end
    end
    local openCount = 0
    for cat, on in pairs(open) do
        if on == true then all[cat] = true; openCount = openCount + 1 end
    end
    local rows, labels = {}, {}
    for cat in pairs(all) do
        local r = { cat = cat, label = U.itemCategoryText(cat), open = open[cat] == true,
            eligible = eligible[cat] == true, held = held[cat], stale = not eligible[cat] and held[cat] == nil }
        if self.mode == "allow" then r.pickable = r.eligible and not r.open else r.pickable = r.open end
        rows[#rows + 1] = r
        labels[r.label] = (labels[r.label] or 0) + 1
    end
    for _, r in ipairs(rows) do
        if labels[r.label] > 1 then r.label = getText(T .. "Paren", r.label, r.cat) end
    end
    EC.sortSafe(rows, function(a, b)
        if a.label ~= b.label then return a.label < b.label end
        return a.cat < b.cat
    end)
    return rows, openCount
end

-- The rows the filter and the search keep, on every page; plus the counts the chips show.
function Batch:filtered()
    local rows, openCount = self:model()
    local out, counts, byCat = {}, { all = #rows, no = 0, yes = 0 }, {}
    local q = self.query
    for _, r in ipairs(rows) do
        byCat[r.cat] = r
        if r.open then counts.yes = counts.yes + 1 else counts.no = counts.no + 1 end
        local keep = self.filter == "all" or (self.filter == "yes") == r.open
        if keep and q ~= nil then
            keep = string.find(string.lower(r.label), q, 1, true) ~= nil
                or string.find(string.lower(r.cat), q, 1, true) ~= nil
        end
        if keep then out[#out + 1] = r end
    end
    return out, counts, byCat, openCount
end

-- A pick the fresh data no longer allows (another admin switched it, a scan now holds it) goes.
function Batch:prune(byCat)
    for cat in pairs(self.picked) do
        local r = byCat[cat]
        if r == nil or not r.pickable then
            self.picked[cat] = nil
            self.pickedCount = self.pickedCount - 1
        end
    end
end

-- ----- actions (the hooks the E2E scenario drives too) -----

function Batch:isOpen() return self:getIsVisible() end

function Batch:open()
    self.mode, self.filter, self.page = "allow", "all", 1
    self.picked, self.pickedCount = {}, 0
    self.preview, self.message, self.sent = false, nil, nil
    self.query, self.searchSeen = nil, ""
    U.setEntryText(self.searchEntry, "")
    ISPanel.setVisible(self, true)
    self:bringToTop()
    self:layout()
    self.wl:invalidateKeyboard()
end

function Batch:close()
    if self.sent ~= nil then return end
    pcall(self.searchEntry.unfocus, self.searchEntry)
    ISPanel.setVisible(self, false)
    self.preview = false
    self.wl:layout()
    self.wl:invalidateKeyboard()
end

function Batch:notice(key)
    if self.pickedCount > 0 then self.message = { text = tr(key) } end
    self.picked, self.pickedCount = {}, 0
end

function Batch:setMode(mode)
    if self.mode == mode or (mode ~= "allow" and mode ~= "close") or self.preview then return end
    self.mode, self.page = mode, 1
    self.filter = mode == "close" and "yes" or "all"
    self:notice("RequestAdmin_PicksCleared")
    self:layout()
end

function Batch:setFilter(f)
    if self.filter == f or FILTER_KEY[f] == nil or self.preview then return end
    self.filter, self.page = f, 1
    self:notice("RequestAdmin_PicksCleared")
    self:layout()
end

function Batch:setPage(n)
    local pages = math.max(1, math.ceil((self.matched or 0) / PAGE_ROWS))
    n = math.max(1, math.min(pages, math.floor(tonumber(n) or 1)))
    if n == self.page then return end
    self.page = n
    self:layout()
end

function Batch:togglePick(cat)
    if self.preview or self.sent ~= nil then return end
    local _, _, byCat = self:filtered()
    local r = byCat[cat]
    if r == nil or not r.pickable then return end
    if self.picked[cat] then
        self.picked[cat] = nil
        self.pickedCount = self.pickedCount - 1
    else
        self.picked[cat] = true
        self.pickedCount = self.pickedCount + 1
    end
    self.message = nil
    self:layout()
end

-- Every pickable row the filter keeps, on every page -- not only the 200 on screen.
function Batch:selectAll()
    if self.preview or self.sent ~= nil then return end
    local rows = self:filtered()
    for _, r in ipairs(rows) do
        if r.pickable and not self.picked[r.cat] then
            self.picked[r.cat] = true
            self.pickedCount = self.pickedCount + 1
        end
    end
    self.message = nil
    self:layout()
end

function Batch:clearPicks()
    if self.preview or self.sent ~= nil then return end
    self.picked, self.pickedCount = {}, 0
    self.message = nil
    self:layout()
end

function Batch:openPreview()
    if self.pickedCount == 0 or self.wl.ruleRev == nil or self.sent ~= nil then return end
    local rows, _, byCat, openCount = self:filtered()
    local onPage = {}
    local first = (self.page - 1) * PAGE_ROWS
    for i = first + 1, math.min(#rows, first + PAGE_ROWS) do onPage[rows[i].cat] = true end
    local items, other, heldCount = {}, 0, 0
    for cat in pairs(self.picked) do
        local r = byCat[cat]
        items[#items + 1] = { cat = cat, label = r and r.label or cat }
        if not onPage[cat] then other = other + 1 end
    end
    for _, r in ipairs(rows) do
        if r.held ~= nil and self.mode == "allow" then heldCount = heldCount + 1 end
    end
    EC.sortSafe(items, function(a, b) return a.label < b.label end)
    local delta = self.mode == "allow" and #items or -#items
    self.previewItems = items
    -- the preview is a statement about one rule revision: it is sent with that revision, and a
    -- newer one withdraws it (checkRev) instead of pairing these picks with rules not reviewed
    self.previewInfo = { count = #items, before = openCount, after = openCount + delta, otherPages = other,
        held = heldCount, ruleRev = self.wl.ruleRev }
    self.preview = true
    self.message = nil
    self:layout()
    self.previewList:setSelectedIndex(1)
    self.wl:invalidateKeyboard()
end

function Batch:back()
    if not self.preview or self.sent ~= nil then return end
    self.preview = false
    self:layout()
    self.wl:invalidateKeyboard()
end

-- Called by the page whenever a whitelist document arrives (a poll, another admin's write, the
-- page's own reload). A preview built on another rule revision is withdrawn and its picks dropped,
-- the same as a whitelist_stale refusal: the admin picks again from the new data. Its own reply is
-- handled by onReply instead (sent is set then).
function Batch:checkRev()
    if not self:isOpen() or not self.preview or self.sent ~= nil then return end
    local info = self.previewInfo
    if info ~= nil and info.ruleRev ~= nil and info.ruleRev == self.wl.ruleRev then return end
    self.preview = false
    self.previewItems, self.previewInfo = nil, nil
    self.picked, self.pickedCount = {}, 0
    self.message = { text = tr("RequestAdmin_BatchStale"), error = true }
    self:layout()
    self.wl:invalidateKeyboard()
end

function Batch:apply()
    local info = self.previewInfo
    if not self.preview or self.sent ~= nil or info == nil or info.ruleRev == nil then return end
    if info.ruleRev ~= self.wl.ruleRev then return self:checkRev() end
    local cats = {}
    for _, item in ipairs(self.previewItems or {}) do cats[#cats + 1] = item.cat end
    if #cats == 0 then return end
    local args = { action = "batch", categories = cats, allowed = self.mode == "allow", ruleRev = info.ruleRev }
    if self.wl:send(args) then
        self.sent = { requestId = args.requestId, allowed = args.allowed, count = #cats }
    else
        -- throttled or the write right is gone: the controller already said which
        self.message = self.wl.owner.message
    end
    self:layout()
end

-- The controller matched the reply to the whitelist page's own request; the page hands it here
-- when it was this batch.
function Batch:onReply(args)
    local sent = self.sent
    self.sent = nil
    if sent == nil then return end
    if args.ok ~= false then
        self.wl.owner.message = { text = getText(T .. (sent.allowed and "RequestAdmin_BatchOpened"
            or "RequestAdmin_BatchClosed"), tostring(sent.count)) }
        self:close()
        return
    end
    self.preview = false
    if args.error == "whitelist_stale" then
        self.picked, self.pickedCount = {}, 0
        self.message = { text = tr("RequestAdmin_BatchStale"), error = true }
    else
        self.message = { text = C.AdminRequests.errorText(args.error, args.detail), error = true }
    end
    self.wl.owner.message = self.message
    self:layout()
    self.wl:invalidateKeyboard()
end

-- Unknown outcome: never resent; the picks go and the file is read again.
function Batch:onTimeout()
    if self.sent == nil then return end
    self.sent = nil
    self.preview = false
    self.picked, self.pickedCount = {}, 0
    self.message = { text = tr("RequestAdmin_Unknown"), error = true }
    self.wl.owner:requestWhitelist()
    self:layout()
end

function Batch:onMode(button) self:setMode(button.internal) end
function Batch:onFilter(button) self:setFilter(button.internal) end
function Batch:onPage(button) self:setPage(self.page + button.internal) end

function Batch:onEscape()
    if self.sent ~= nil then return true end
    if self.preview then self:back() else self:close() end
    return true
end

function Batch:keyboardTargets()
    local out = {}
    local function group(label, buttons)
        local shown = {}
        for _, b in ipairs(buttons) do
            if b:getIsVisible() then shown[#shown + 1] = b end
        end
        if #shown > 0 then out[#out + 1] = { kind = "group", label = label, controls = shown } end
    end
    if self.preview then
        out[#out + 1] = { kind = "list", control = self.previewList,
            label = getText(T .. (self.mode == "allow" and "RequestAdmin_ListOpen" or "RequestAdmin_ListClose"),
                tostring(self.pickedCount)) }
        group(tr("RequestAdmin_BatchTitle"), self.previewButtons)
        return out
    end
    group(tr("RequestAdmin_BatchTitle"), self.topButtons)
    out[#out + 1] = { kind = "entry", control = self.searchEntry._entry, frame = self.searchEntry,
        label = tr("Admin_Wl_CatSearchLabel") }
    group(tr("RequestAdmin_Filters"), self.filterButtons)
    group(tr("RequestAdmin_Filters"), self.pickButtons)
    out[#out + 1] = { kind = "list", control = self.list, label = tr("Admin_Wl_ViewCats") }
    group(tr("RequestAdmin_Decide"), self.footButtons)
    return out
end

-- ----- rows -----

function Batch:row(r, width, rowHeight)
    local lh = lineH()
    local e = { cat = r.cat, label = r.label, pickable = r.pickable, picked = self.picked[r.cat] == true,
        held = self.mode == "allow" and r.held ~= nil or nil, line1Y = 5, line2Y = 5 + lh }
    local x = PAD
    e.boxSize = math.min(math.max(14, fontH.small + 4), 24)
    if r.pickable then
        e.boxX, e.boxY = x, math.max(2, math.floor((rowHeight - e.boxSize) / 2))
    end
    e.nameX = x + e.boxSize + 8
    if e.picked then e.stateText = tr("RequestAdmin_Picked")
    elseif r.pickable then e.stateText = tr("RequestAdmin_Pick")
    elseif e.held then e.stateText = tr("RequestAdmin_Held")
    else e.stateText = tr("RequestAdmin_Same") end
    e.stateX = math.max(e.nameX + 40, width - PAD - textWidth(e.stateText))
    e.stateY = math.floor((rowHeight - fontH.small) / 2)
    local textW = math.max(0, e.stateX - 8 - e.nameX)
    e.nameText = fitText(r.label, textW)
    local meta = r.cat .. " / " .. tr(r.open and "Admin_Wl_On" or "Admin_Wl_Off")
    if e.held then
        meta = meta .. " / " .. (getTextOrNull(T .. "RequestAdmin_Held_" .. tostring(r.held)) or tr("RequestAdmin_Held_unknown"))
    elseif r.stale then
        meta = meta .. " / " .. tr("Admin_Wl_Unknown")
    end
    e.metaText = fitText(meta, textW)
    return e
end

function Batch:rebuild()
    local rows, counts, byCat = self:filtered()
    self:prune(byCat)
    self.matched, self.counts = #rows, counts
    local pages = math.max(1, math.ceil(#rows / PAGE_ROWS))
    if self.page > pages then self.page = pages end
    self.pages = pages
    local pickable, heldIn = 0, 0
    for _, r in ipairs(rows) do
        if r.pickable then pickable = pickable + 1 end
        if self.mode == "allow" and r.held ~= nil then heldIn = heldIn + 1 end
    end
    self.pickableCount, self.heldCount = pickable, heldIn
    local out = {}
    local width = math.max(120, self.list.width - 12)
    local first = (self.page - 1) * PAGE_ROWS
    for i = first + 1, math.min(#rows, first + PAGE_ROWS) do
        out[#out + 1] = self:row(rows[i], width, self.list.rowHeight)
    end
    self.list:setItems(out)
    self.rangeText = #rows == 0 and tr("Admin_Wl_NoCatMatch")
        or getText(T .. "RequestAdmin_Range", tostring(first + 1), tostring(math.min(#rows, first + PAGE_ROWS)), tostring(#rows))
    local preview = {}
    if self.preview then
        local pw = math.max(120, self.previewList.width - 12)
        for _, item in ipairs(self.previewItems or {}) do
            preview[#preview + 1] = { cat = item.cat, label = item.label, line1Y = 4, line2Y = 4,
                nameX = PAD, nameText = fitText(item.label, pw - PAD * 2 - textWidth(item.cat) - 12),
                metaText = "", stateText = item.cat, stateX = math.max(PAD, pw - PAD - textWidth(item.cat)),
                stateY = 4, pickable = false }
        end
    end
    self.previewList:setItems(preview)
end

-- ----- enabling / geometry -----

function Batch:updateEnabled()
    local write = self.wl.owner:writeAllowed() and self.sent == nil
    local selecting = write and not self.preview
    for _, b in ipairs(self.modeButtons) do b:setEnable(selecting); b.active = b.internal == self.mode end
    for _, b in ipairs(self.filterButtons) do b:setEnable(selecting); b.active = b.internal == self.filter end
    self.closeButton:setEnable(self.sent == nil)
    U.setEntryEditable(self.searchEntry, selecting)
    self.selectAllButton:setEnable(selecting and (self.pickableCount or 0) > 0)
    self.clearButton:setEnable(selecting and self.pickedCount > 0)
    self.prevButton:setEnable(selecting and self.page > 1)
    self.nextButton:setEnable(selecting and self.page < (self.pages or 1))
    self.previewButton:setEnable(selecting and self.pickedCount > 0 and self.wl.ruleRev ~= nil)
    self.backButton:setEnable(self.sent == nil)
    local locked = self.previewInfo and self.previewInfo.ruleRev
    self.applyButton:setEnable(write and self.preview and locked ~= nil and locked == self.wl.ruleRev)
end

function Batch:previewLines(width)
    local i = self.previewInfo or {}
    local lines = {}
    local function add(s, token)
        for _, line in ipairs(U.wrapText(s, width, 4)) do lines[#lines + 1] = { text = line, token = token } end
    end
    local allow = self.mode == "allow"
    add(getText(T .. (allow and "RequestAdmin_SumOpen" or "RequestAdmin_SumClose"), tostring(i.count or 0),
        tostring(i.before or 0), tostring(i.after or 0)), "text")
    if (i.otherPages or 0) > 0 then add(getText(T .. "RequestAdmin_OtherPages", tostring(i.otherPages)), "warn") end
    add(tr("RequestAdmin_Scope"), "textMuted")
    local counts = self.wl.whitelist and self.wl.whitelist.counts or {}
    add(getText(T .. "RequestAdmin_KeepRules", tostring(counts.types or 0), tostring(counts.excludeTypes or 0)), "textMuted")
    if allow and (i.held or 0) > 0 then add(getText(T .. "RequestAdmin_HeldWarn", tostring(i.held)), "warn") end
    add(tr(allow and "RequestAdmin_OpenRule" or "RequestAdmin_CloseWarn"), allow and "textFaint" or "errorText")
    return lines
end

local function chipRow(buttons, visible, x, y, width, height)
    for _, b in ipairs(buttons) do b.wanted = true end
    C.AdminWhitelist.chipRow(buttons, visible, x, y, width, height)
end

function Batch:layout()
    local w, h = self.width, self.height
    local lh, eh, ch = lineH(), entryH(), chipH()
    local g = {}
    self.g = g
    local on = self:getIsVisible()
    local selecting = on and not self.preview
    local preview = on and self.preview
    local innerW = math.max(120, w - PAD * 2)
    -- the chips' counts come from the model, so the rows are rebuilt before they are labelled
    self:rebuild()
    local counts = self.counts or {}
    for _, b in ipairs(self.filterButtons) do
        b.fullTitle = getText(T .. FILTER_KEY[b.internal], tostring(counts[b.internal] or 0))
    end
    self.selectAllButton.fullTitle = getText(T .. (self.mode == "allow" and "RequestAdmin_SelectAllOpen"
        or "RequestAdmin_SelectAllClose"), tostring(self.pickableCount or 0))
    self.previewButton.fullTitle = getText(T .. (self.mode == "allow" and "RequestAdmin_PreviewOpen"
        or "RequestAdmin_PreviewClose"), tostring(self.pickedCount))
    self.previewButton.style = self.mode == "allow" and "primary" or "danger"
    self.applyButton.fullTitle = getText(T .. (self.mode == "allow" and "RequestAdmin_ApplyOpen"
        or "RequestAdmin_ApplyClose"), tostring(self.pickedCount))
    self.applyButton.style = self.mode == "allow" and "primary" or "danger"

    local y = CARD_TITLE_H + 4
    chipRow(self.topButtons, on, PAD, y, innerW, ch)
    y = y + ch + 4
    local search = self.searchEntry
    if not selecting and search:isFocused() then search:unfocus() end
    search:setVisible(selecting)
    search:setX(PAD); search:setY(y)
    search:setWidth(math.max(120, math.min(260, math.floor(innerW * 0.35))))
    search:setHeight(eh)
    chipRow(self.filterButtons, selecting, PAD + search.width + PAD, y + math.floor((eh - ch) / 2),
        innerW - search.width - PAD, ch)
    y = y + eh + 4
    chipRow(self.pickButtons, selecting, PAD, y, math.floor(innerW * 0.6), ch)
    g.matchedX = PAD + math.floor(innerW * 0.6) + PAD
    g.matchedY = y + math.floor((ch - fontH.small) / 2)
    g.matchedW = math.max(0, w - PAD - g.matchedX)
    g.matchedText = getText(T .. "RequestAdmin_Matched", tostring(self.matched or 0), tostring(self.heldCount or 0))
    y = y + ch + 4

    local footY = h - PAD - ch
    g.footY = footY
    g.messageY = footY - lh
    g.footText = getText(T .. "RequestAdmin_BatchPicked", tostring(self.pickedCount)) .. "   " .. (self.rangeText or "")
    local footTextW = math.min(textWidth(g.footText) + PAD, math.floor(innerW * 0.5))
    g.footTextW = footTextW - PAD
    chipRow(self.footButtons, selecting, PAD + footTextW, footY, innerW - footTextW, ch)
    U.placeList(self.list, selecting, PAD, y, innerW, math.max(lh, g.messageY - 2 - y))

    g.preview = nil
    if preview then
        local py = CARD_TITLE_H + 4 + ch + 4
        g.preview = self:previewLines(innerW)
        g.previewY = py
        py = py + #g.preview * (lh - 2) + 6
        chipRow(self.previewButtons, true, PAD, footY, innerW, ch)
        U.placeList(self.previewList, true, PAD, py, innerW, math.max(lh, g.messageY - 2 - py))
    else
        chipRow(self.previewButtons, false, PAD, footY, innerW, ch)
        U.placeList(self.previewList, false, PAD, 0, innerW, lh)
    end
    -- the rows were built before the lists had their width: once more at the real one
    if on then self:rebuild() end
    self:updateEnabled()
end

function Batch:resize(width, height)
    if self.width ~= width then self:setWidth(width) end
    if self.height ~= height then self:setHeight(height) end
    if self:getIsVisible() then self:layout() end
end

function Batch:prerender()
    local g = self.g
    if g == nil then return end
    U.theme:fill(self, 0, 0, self.width, self.height, "surface", nil, 1)
    U.card(self, 0, 0, self.width, self.height, tr("RequestAdmin_BatchTitle"))
    if g.preview then
        local y = g.previewY
        for _, line in ipairs(g.preview) do
            text(self, line.text, PAD, y, line.token)
            y = y + lineH() - 2
        end
    else
        text(self, fitText(g.matchedText, g.matchedW), g.matchedX, g.matchedY, "textFaint")
        text(self, fitText(g.footText, g.footTextW), PAD, g.footY + math.floor((chipH() - fontH.small) / 2),
            self.pickedCount > 0 and "accent" or "textFaint")
    end
    local note = self.message
    if note == nil and self.wl.ruleRev == nil then note = { text = tr("RequestAdmin_NoRuleRev"), error = true } end
    if note == nil and self.wl.batchInfo == nil then note = { text = tr("RequestAdmin_NoBatchData"), error = true } end
    if note ~= nil then
        text(self, fitText(note.text, self.width - PAD * 2), PAD, g.messageY, note.error and "errorText" or "textMuted")
    end
end

function Batch:render() end
function Batch:onMouseDown() return true end

-- the search box's own pause-free filter: the rows are local, nothing is sent
function Batch:tick()
    if not self:getIsVisible() then return end
    local typed = U.entryText(self.searchEntry)
    if typed == self.searchSeen then return end
    self.searchSeen = typed
    local raw = string.match(typed, "^%s*(.-)%s*$")
    local q = raw ~= "" and string.lower(raw) or nil
    if q == self.query then return end
    self.query, self.page = q, 1
    self:notice("RequestAdmin_PicksCleared")
    self:layout()
end

function P.create(wl)
    local o = ISPanel:new(0, 0, 600, 300)
    setmetatable(o, Batch)
    o.background = false
    o.wl = wl
    o.mode, o.filter, o.page = "allow", "all", 1
    o.picked, o.pickedCount = {}, 0
    o.preview = false
    o.searchSeen = ""
    o:initialise()
    o:instantiate()
    ISPanel.setVisible(o, false)
    return o
end

return P
