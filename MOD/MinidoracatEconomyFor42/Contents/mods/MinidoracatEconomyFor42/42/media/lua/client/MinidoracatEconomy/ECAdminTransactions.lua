-- MinidoracatEconomyFor42 -- admin money flow page (client). Adds exactly one namespace:
-- C.AdminTransactions.
--
--   C.AdminTransactions.create(owner, send, isPending, newRequestId)
--       an initialised ISPanel child, NOT added (the admin controller addChild's it) and never
--       sends a command. The three transport functions are the controller's own: they are plain
--       functions, always called as self.send(...) / self.isPending(...) / self.newRequestId(),
--       never with ":".
--
-- The controller owns the window chrome, the sub tab bar, the footer and the opaque backdrop the
-- money views are read against; it positions this child at x = 0, y = bodyY, (width, bodyH) and
-- keeps it visible exactly while the Transactions tab is open and reading is allowed. Everything
-- from the card frame down belongs to this file: the search box, the keyword match mode, the
-- exact account, the exact item, the currency chips, the account class combo, the shared filter
-- row, the list of committed transactions (admin.transactions) and one transaction's whole
-- record (admin.transaction).
--
-- Three questions the page can ask, and they are not the same question:
--   account   an exact, case-sensitive account: it is picked from the shared player picker, and
--             it is compared against the accounts of the postings only. A short username can
--             never match a longer one, and it is never confused with an actor or a reason that
--             happens to mention the name.
--   item      an exact fullType, picked from the shared item picker.
--   keyword   free text over the identifiers an admin has in hand, 'contains' or 'exact'. When
--             C.ItemNames can name items in the current language (or in English), the keyword is
--             also resolved into the fullTypes it names and those go with the request, so a
--             Chinese or English item name really does narrow the read on the server. The item
--             set is never applied here: the server's 200-row bound has to count matches, so a
--             page of 200 unrelated rows filtered down to none afterwards is exactly what this
--             page must not do.
--
-- What the page borrows from the controller (and nothing else):
--   owner:readAllowed()   the permission gate both sides collapse on
--   owner.dialog          the modal flag (a write dialog owns the panel while it is open)
--   owner.message         the shared footer line
--   owner.offsetMin       the window's timezone offset, mirrored onto the page for the calendar
--   owner.owner           the root window, the only thing C.Keyboard.invalidate accepts
--
-- The controller also hands the page what belongs to it and to nothing else:
--   Page:show(group, filters)     filters = { account?, item?, query?, txId?, ts?, fromMs?, toMs? };
--                                 txId with ts opens that one record over the single civil day it
--                                 happened on; fromMs / toMs (toMs exclusive) set the date boxes
--   Page:onPlayersReply(args)     an admin.players reply the account picker asked for
--   Page:onViewChanged(scope)     'transactions' changed on the server: read again when visible
--   Page:isModal() / onEscape()   the item picker overlay this page puts over itself
--
-- Reading a row and opening it are one gesture with two answers: the row body picks the
-- transaction and opens the shared detail window (C.DetailWindow) on it -- first the summary the
-- list snapshot already carries, then the whole record (every posting, both balance chains) when
-- the second read lands. Nothing is spelled out inside the card any more: there is no preview
-- band eating the rows, no full-summary mode that drops the list, and no second view. The list
-- keeps its conditions, its page and its scroll while a record is being read.
--
-- Painting rules are the controller's: rows, wrapped text and truncation are rebuilt when data
-- arrives, when the filter changes or when the geometry changes -- never per frame. The page owns
-- no Events hook and no timer of its own: the controller calls tick(now) while this page is the
-- one on screen.

require "ISUI/ISPanel"
require "ISUI/ISComboBox"
require "ISUI/ISScrollBar"
require "MinidoracatEconomy/ECWidgets"
require "MinidoracatEconomy/ECDetailWindow"
require "MinidoracatEconomy/ECPanelWidgets"
require "MinidoracatEconomy/ECPlayerPicker"
require "MinidoracatEconomy/ECItemPicker"
require "MinidoracatEconomy/ECItemNames"

local EC = MinidoracatEconomy
local C = EC.Client
local U = C.UI
local closeCombo = C.PanelWidgets.closeCombo
local Detail = C.DetailWindow
local PlayerPicker = C.PlayerPicker
local ItemPicker = C.ItemPicker
local ItemNames = C.ItemNames

local P = {}
C.AdminTransactions = P

local PAD, T = U.PAD, U.T
local CARD_TITLE_H = U.CARD_TITLE_H
local fontH = U.fontH
local fill, text, textWidth, fitText = U.fill, U.text, U.textWidth, U.fitText
local stampText, amountText, signedText, card = U.stampText, U.amountText, U.signedText, U.card
local accountName, reasonText, dateText = U.accountName, U.reasonText, U.dateText
local Button = U.Button
local newEntry, entryText, setEntryText, setEntryEditable = U.newEntry, U.entryText, U.setEntryText, U.setEntryEditable
local errorText, currencyName, itemName = U.adminErrorText, U.currencyName, U.itemName

-- The sources the server sorts every committed transaction into: a fixed enumeration, never what
-- a reply happened to carry, so a search that matched nothing still offers every other source to
-- switch to. "all" is the filter row's own first chip.
local TX_GROUPS = { "shop_buy", "shop_sell", "market", "auction", "transfer", "rewards", "admin", "mod", "exchange", "other" }
local TX_MATCH_MODES = { "contains", "exact" }
local TX_RANGE_MAX_MS = 62 * 86400000   -- the span one read may cover; the server enforces the same
local TX_DEBOUNCE_MS = 650              -- typing (a word or a day) costs one command per pause
local TX_QUERY_CHARS = 96               -- a whole transaction id fits, so one can be pasted in
local TX_QUERY_BYTES = 128              -- what the server accepts; a CJK word is three bytes a letter
local TX_ACCOUNT_BYTES = 64             -- what the server accepts for the exact account
local TX_ITEM_BYTES = 128               -- and for one fullType
local TX_ITEM_TYPES_MAX = 256           -- the resolved item set the server will take

-- the ids a payload may name; anything else it holds stays out of the panel
local TX_REF_KEYS = { "auctionId", "listingId", "orderId" }

-- The filter sheet keeps a gutter for its own scrollbar (17 px wide, 4 px clear of the row), so a
-- condition never lands under the bar that scrolls it.
local SHEET_GUTTER = 21

local function tr(key) return getText(T .. key) end
local function lineH() return fontH.small + 6 end
local function entryH() return math.max(26, fontH.small + 12) end
local function listRowH() return lineH() * 2 + 12 end
local function chipH() return math.max(24, fontH.small + 6) end

local function txGroupText(group)
    return getTextOrNull(T .. "Admin_Tx_Group_" .. tostring(group)) or U.unknownText("tx group", group)
end

-- "120 倖存幣  3 貓幣": every currency on its own line of the same string, never a sum. The
-- figures are what the postings moved -- a hold turning into a payment moves twice, and two
-- currencies share no unit -- so this is an amount changed, not revenue and not a net (the
-- postings of one transaction always add up to nothing). This server's currencies first and
-- whatever else the reply carried after them, so the order never jumps between rows.
local function txAmountText(amounts)
    if type(amounts) ~= "table" then return "-" end
    local out, seen = nil, {}
    for _, id in ipairs(EC.CURRENCY_ORDER) do
        seen[id] = true
        local n = tonumber(amounts[id])
        if n then out = (out and (out .. "  ") or "") .. amountText(n) .. " " .. currencyName(id) end
    end
    local rest = {}
    for id in pairs(amounts) do
        if not seen[id] and tonumber(amounts[id]) then rest[#rest + 1] = tostring(id) end
    end
    EC.sortSafe(rest, function(a, b) return a < b end)
    for _, id in ipairs(rest) do
        out = (out and (out .. "  ") or "") .. amountText(tonumber(amounts[id])) .. " " .. currencyName(id)
    end
    return out or "-"
end

-- "100 -> 80" for one bucket of one account. A bound the event never carried reads "-": a
-- printed 0 would claim the wallet was empty.
local function beforeAfterText(before, after)
    local a, b = tonumber(before), tonumber(after)
    return getText(T .. "Admin_Tx_BeforeAfter", a and amountText(a) or "-", b and amountText(b) or "-")
end

-- The initiating integration or actor, otherwise a related internal account. This is an
-- origin label, not a claim about the direction or sign of a posting.
local function txSourceName(d)
    if d.kind == "exchange_deposit" then
        -- payload.sourceMod is the deposit source's id (rows written before sources carry "discord")
        local id = type(d.sourceMod) == "string" and d.sourceMod ~= "" and d.sourceMod or EC.EXCHANGE_SOURCE_DEFAULT
        return C.exchangeSourceName(id)
    end
    if type(d.sourceMod) == "string" and d.sourceMod ~= "" then
        return accountName("MOD:" .. d.sourceMod)
    end
    if type(d.actor) == "string" and d.actor ~= "" then return U.actorText(d.actor) end
    for _, account in ipairs(type(d.accounts) == "table" and d.accounts or {}) do
        local cls = EC.accountClass(account)
        if cls ~= nil and cls ~= "player" then return accountName(account) end
    end
    return "-"
end

-- Every account of one transaction, by name. Never fitted to a width: the readers that show this
-- wrap and scroll.
local function txAccountsText(accounts)
    if type(accounts) ~= "table" or #accounts == 0 then return "-" end
    local out = accountName(accounts[1])
    local sep = tr("Admin_Set_ListSep")
    for i = 2, #accounts do out = out .. sep .. accountName(accounts[i]) end
    return out
end

-- One posting as its own lines: who moved, in which bucket, how much, and both balance chains.
-- Money that only changed bucket still shows the amount that moved; the pairs say which side it
-- left and which side it landed on.
local function txPostingLines(out, index, p)
    out[#out + 1] = getText(T .. "Admin_Tx_Field_Posting", tostring(index),
        accountName(p.account))
    local amount = tonumber(p.amount)
    local label = amount and signedText(amount) or "-"
    if amount and type(p.currency) == "string" and p.currency ~= "" then
        label = label .. " " .. currencyName(p.currency)
    end
    out[#out + 1] = "  " .. getText(T .. "Admin_Tx_Pair", tr("Admin_Tx_Amount"), label)
    out[#out + 1] = "  " .. getText(T .. "Admin_Tx_Pair", tr("Admin_Tx_Field_Bucket"),
        tr(p.bucket == "reserved" and "Admin_Tx_Reserved" or "Admin_Tx_Available"))
    out[#out + 1] = "  " .. getText(T .. "Admin_Tx_Pair", tr("Admin_Tx_Available"),
        beforeAfterText(p.availableBefore, p.availableAfter))
    out[#out + 1] = "  " .. getText(T .. "Admin_Tx_Pair", tr("Admin_Tx_Reserved"),
        beforeAfterText(p.reservedBefore, p.reservedAfter))
end

-- One chip row of the card. The slot is budgeted, never natural: a long translation truncates
-- its own label instead of pushing a chip out of the card. `skipA` / `skipB` are the chips this
-- size of card does not offer at all.
local function txButtonRow(buttons, visible, x, y, width, height, skipA, skipB)
    local count = #buttons - (skipA and 1 or 0) - (skipB and 1 or 0)
    local cap = math.max(24, (width - math.max(0, count - 1) * 6) / math.max(1, count))
    for _, button in ipairs(buttons) do
        local offered = button ~= skipA and button ~= skipB
        button:setVisible(visible and offered)
        if offered then
            local bw = math.min(textWidth(button.fullTitle) + 20, cap)
            button:setX(x); button:setY(y); button:setWidth(bw); button:setHeight(height)
            U.setButtonTitle(button, button.fullTitle)
            x = x + bw + 6
        end
    end
    return x
end

-- "Market sale  Hammer x1": the kind and the item it moved, the head of a row and of the card; a
-- buy order's own transactions (create, raise, release) name it as a group when it takes several types.
local function txHeadText(e)
    local head = U.kindText(tostring(e.kind or "?"))
    if type(e.item) == "string" and e.item ~= "" then
        head = head .. "  " .. C.wantedName(e.item, e.kinds)
        -- an event that never carried a lot size says nothing rather than inventing one
        local qty = math.floor(tonumber(e.qty) or 0)
        if qty > 1 then head = head .. "  " .. getText(T .. "Market_Lot", tostring(qty)) end
    end
    return head
end

-- The one currency an amount speaks in, out of a per-currency map (a row's flow or its moved
-- amounts): the currency the read was narrowed to, else this server's first currency the map
-- carries, else whatever other one it carried.
local function flowCurrency(map, cur)
    if type(map) ~= "table" then return nil end
    if cur ~= nil then return map[cur] ~= nil and cur or nil end
    for _, id in ipairs(EC.CURRENCY_ORDER) do
        if map[id] ~= nil then return id end
    end
    for id in pairs(map) do return tostring(id) end
    return nil
end

-- The amount of one transaction with its direction (the server's St.flows split): money players
-- traded with each other (t), else what entered the players' side (+, positive) or left it (-,
-- negative). Returns value, token, icon, currency; nil when the row carries no flow (an older
-- server) or the flow nets to nothing (a hold that only changed bucket) -- the caller keeps the
-- moved amount then.
local function flowAmount(flow, cur)
    local id = flowCurrency(flow, cur)
    if id == nil then return nil end
    local f = flow[id]
    if type(f) ~= "table" then return nil end
    local t = tonumber(f.t) or 0
    if t > 0 then return amountText(t), "text", "transactions", id end
    local net = (tonumber(f.i) or 0) - (tonumber(f.o) or 0)
    if net == 0 then return nil end
    return signedText(net), net > 0 and "positive" or "negative", nil, id
end

-- "Alice -> Bob": who paid and who was paid. One side alone is that side; neither is nil.
local function txPartiesText(e)
    local payer = (type(e.payer) == "string" and e.payer ~= "") and e.payer or nil
    local payee = (type(e.payee) == "string" and e.payee ~= "") and e.payee or nil
    if payer ~= nil and payee ~= nil then
        return getText(T .. "TxCard_Parties", accountName(payer), accountName(payee))
    end
    if payer ~= nil then return accountName(payer) end
    if payee ~= nil then return accountName(payee) end
    return nil
end

-- "Tax 2": the fee or the tax a trade or a transfer paid into SYSTEM_BURN, in `cur` when it has
-- one, else in the first currency it carries. nil when there was none.
local function txFeeText(e, cur)
    local fee = e.fee
    if type(fee) ~= "table" then return nil end
    local n = cur ~= nil and tonumber(fee[cur]) or nil
    if n == nil then
        for _, id in ipairs(EC.CURRENCY_ORDER) do
            n = n or tonumber(fee[id])
        end
    end
    if n == nil or n <= 0 then return nil end
    return getText(T .. "TxCard_RowFee", tr(U.FEE_KEY[tostring(e.kind)] or "Wallet_Col_Fee"), amountText(n))
end

-- What one posting did, by its account, its sign and its bucket. A move between one wallet's two
-- buckets (the same account and currency, the other bucket, the opposite amount) is a hold or a
-- release, never a payment; money taken out of a hold elsewhere says it came from the hold.
local function postingRole(kind, postings, p, amount)
    local reserved = p.bucket == "reserved"
    local paired = false
    for _, q in ipairs(postings) do
        if type(q) == "table" and q ~= p and q.account == p.account and q.currency == p.currency
            and (q.bucket == "reserved") ~= reserved and tonumber(q.amount) == -amount then
            paired = true
            break
        end
    end
    if paired then
        if reserved then return tr("TxCard_Role_Reserve") end
        return tr(amount < 0 and "TxCard_Role_Hold" or "TxCard_Role_Release")
    end
    local cls = EC.accountClass(p.account)
    local key
    if cls == "burn" and amount > 0 then
        key = U.FEE_KEY[kind] or "TxCard_Role_Burn"
    elseif cls == "mint" and amount < 0 then
        key = "TxCard_Role_Mint"
    else
        key = amount < 0 and "TxCard_Role_Pay" or "TxCard_Role_Receive"
    end
    if reserved then return tr(key) .. tr("TxCard_Sep") .. tr("Admin_Tx_Reserved") end
    return tr(key)
end

local Page = ISPanel:derive("MinidoracatEconomyAdminTxPage")

-- ----- controls -----

-- The list view is one row of everyday conditions over one read-only list: the keyword, then the
-- shared filter row (the source, the days, the sort, the page). The advanced conditions -- the
-- exact account and the exact item, the currency, the keyword's match mode and the account
-- class -- fold behind one "more filters" chip under it, and the standing notes behind one help
-- chip that opens the shared detail window. A picked row opens its record in that same window,
-- a second read on its own command so the two can never overwrite each other's answer.
function Page:createChildren()
    self.txEntry = newEntry(240, entryH(), { maxLen = TX_QUERY_CHARS, clear = true,
        placeholder = tr("Admin_Tx_Search") })
    self.txEntry._entry.target = self
    self.txEntry._entry.onTextChangeFunction = Page.onTxSearch
    self:addChild(self.txEntry)
    -- the keyword's own mode: one field's whole value, or any field containing the text
    self.txModeButtons = {}
    for _, mode in ipairs(TX_MATCH_MODES) do
        local title = tr("Admin_Tx_Match_" .. mode)
        local b = Button.create(0, 0, textWidth(title) + 20, 22, title, self, Page.onTxMatchMode, "chip")
        b.internal = mode
        b.active = mode == "contains"
        self:addChild(b)
        self.txModeButtons[#self.txModeButtons + 1] = b
    end
    self.txCurButtons = {}
    local txCurKeys = { "all" }
    for _, id in ipairs(EC.CURRENCY_ORDER) do txCurKeys[#txCurKeys + 1] = id end
    for _, id in ipairs(txCurKeys) do
        local title = id == "all" and tr("Filter_All") or currencyName(id)
        local b = Button.create(0, 0, textWidth(title) + 20, 22, title, self, Page.onTxCurrency, "chip")
        b.internal = id
        b.active = id == "all"
        self:addChild(b)
        self.txCurButtons[#self.txCurButtons + 1] = b
    end
    local accountCombo = ISComboBox:new(0, 0, 110, entryH(), self, Page.onTxAccountClass)
    accountCombo:initialise()
    accountCombo:instantiate()
    accountCombo.doRepaintStencil = true
    accountCombo.backgroundColor = U.color("well")
    accountCombo.borderColor = U.color("border")
    accountCombo.textColor = U.color("text")
    accountCombo.backgroundColorMouseOver = U.color("hover")
    accountCombo:addOptionWithData(U.accountClassName("all"), "all", tr("Admin_Tx_ClassHint"))
    for _, class in ipairs(EC.ACCOUNT_CLASSES) do
        accountCombo:addOptionWithData(U.accountClassName(class), class, tr("Admin_Tx_ClassHint"))
    end
    accountCombo:setWidthToOptions(110)
    self.txAccountCombo = accountCombo
    self:addChild(accountCombo)
    -- the shared filter row (UI.FilterBar): the source and the days are the server's own
    -- conditions (no field: the bar keeps the state and this page sends it), the sort and the
    -- page are local over the page the server sent. A rev-12 framework folds the sources into
    -- one dropdown and the days behind a "custom dates..." chip, so the row fits beside the
    -- keyword; a rev-11 framework keeps its chips and the row goes under the keyword.
    local fw = U.framework
    self.txOneRow = (fw.API_REVISION or 0) >= 12 and fw.CAPABILITIES.filterBarModes == true
    self.txF = fw.FilterBar.new({
        parent = self, target = self, theme = U.theme, height = math.max(22, fontH.small + 8),
        pager = "inline",
        kinds = { label = txGroupText, title = tr("Admin_Tx_Group") },
        dates = {},
        sorts = { { id = "time", label = tr("Filter_Sort_time"), field = "ord" } },
        dateToggle = self.txOneRow, kindsDropdown = self.txOneRow,
        onChange = function(page) page:onTxFilterChanged(); page:updateEnabled() end,
        onLayout = function(page) page:layout() end,
    })
    -- the account class is an advanced condition: the page places the combo itself
    self.txAccountW = accountCombo.width
    -- the source chips are an enumeration, not whatever a reply happened to carry: a search that
    -- matched nothing still offers every other source to switch to
    self.txF:setKinds(TX_GROUPS)
    self.txKindSig = self.txF:getKind()
    self.txDateSig = self:txDateText()
    self.txList = U.newTable(U.AdminHistoryCell, listRowH())
    -- the body of a row reads: it picks the transaction (by id, so a page turn keeps the pick)
    -- and opens the record in the shared detail window. The row carries no control of its own,
    -- so the whole width belongs to the text.
    self.txList.onSelect = function(_, item)
        self:onTxSelect(item)
    end
    self:addChild(self.txList)
    -- the list view's own chips: clear every server-side filter, ask a refused or timed-out read
    -- again
    local function chip(label, handler, internal)
        local b = Button.create(0, 0, textWidth(label) + 20, 22, label, self, handler, "chip")
        b.internal = internal
        self:addChild(b)
        return b
    end
    self.txClearButton = chip(tr("Admin_Tx_Clear"), Page.onTxClear, "clear")
    self.txRetryButton = chip(tr("Admin_Tx_Retry"), Page.onTxRetry, "retry")
    self.txFilterButton = chip(tr("Admin_Tx_Filters"), Page.onTxFilters, "filters")
    -- the advanced conditions open and close under this one chip; it counts the ones that are set
    self.txMoreButton = chip(tr("Admin_Tx_More"), Page.onTxMore, "more")
    self.txHelpButton = chip(tr("Admin_Help"), Page.onTxHelp, "help")
    self.txActionButtons = { self.txFilterButton, self.txMoreButton, self.txClearButton,
        self.txRetryButton, self.txHelpButton }
    -- the compact card hides the filter row: these two turn the local page from the action row
    self.txPrevButton = chip(tr("Market_Prev"), Page.onTxPage, -1)
    self.txNextButton = chip(tr("Market_Next"), Page.onTxPage, 1)
    -- the exact account and the exact item: each is picked, each is cleared, and neither is ever
    -- changed by typing a keyword
    self.txAccountClearButton = chip(tr("Admin_Tx_AccountClear"), Page.onTxAccountClear, "accountClear")
    self.txItemButton = chip(tr("Admin_Pick_Title"), Page.onTxItemPick, "itemPick")
    self.txItemClearButton = chip(tr("Admin_Tx_ItemClear"), Page.onTxItemClear, "itemClear")
    -- The filter sheet's own scrollbar. A short window folds the conditions into a viewport;
    -- every control in it is still positioned by layout(), so this bar only moves the page's own
    -- offset (getYScroll / setYScroll answer it) and the engine's scroll is never used.
    self.txSheetBar = ISScrollBar:new(self, true)
    self.txSheetBar:initialise()
    self:addChild(self.txSheetBar)
    self.txSheetBar:setAnchorLeft(true)
    self.txSheetBar:setAnchorRight(false)
    self.txSheetBar:setAnchorBottom(false)
    self.txSheetBar:setVisible(false)

    -- The shared player picker. It is a plain object, not a widget: it adds its own two children
    -- (the box, then the candidate list) onto this page, so it is created here -- after
    -- everything the list has to drop over, before the overlay that has to cover it. It owns no
    -- Events hook (the framework field runs its own debounce), and admin.players replies reach
    -- it through the controller as onPlayersReply.
    self.txAccountPicker = PlayerPicker.create(self, self.send, self.isPending, self.newRequestId,
        function(entry) self:onAccountPicked(entry) end, "transactions")
    -- and the item picker overlay is added last of all: it paints over the whole page
    self.itemPicker = ItemPicker.create(self, "shop",
        function(record) self:onItemPicked(record) end,
        function() self:onItemPickCancelled() end)
    self:addChild(self.itemPicker)

    self:layout()
end

-- ----- the keyword's item set (C.ItemNames) -----

-- What the keyword names, as fullTypes, so the server can narrow the read itself. Three answers
-- are not the same and none of them is "no matching transactions":
--   not ready   the index is still loading: the rows on screen stay up and are labelled, and the
--               read goes out exactly once, when the index is ready
--   too broad   the keyword names more items than one request may carry: said out loud, never
--               silently cut to the first 256
--   {}          the keyword really names no item -- the read still goes out, because the keyword
--               also matches ids, accounts and reasons
-- A finished index that could not read every MOD still answers: the search runs on the real
-- names it does hold, and the MODs it could not read are copied out here, so the answer this
-- read produces can name them instead of letting an empty list pass for "there were none".

-- The gaps the index reports, as this page's own copy. The module keeps one growing list for the
-- whole session; an answer on screen has to stand by the state it was actually read under.
function Page:txNamesGapList()
    local names, _, gaps = ItemNames.status()
    if names ~= "partial" or type(gaps) ~= "table" then return nil end
    local out = {}
    for _, gap in ipairs(gaps) do
        if type(gap) == "table" and type(gap.modId) == "string" and gap.modId ~= "" then
            out[#out + 1] = { modId = gap.modId, reason = tostring(gap.reason or "unknown") }
        end
    end
    return #out > 0 and out or nil
end

function Page:resolveItemTypes()
    self.txNamesDirty = false
    local query = self.txQuery
    if query == nil then
        self.txItemTypes, self.txItemTypesKey = nil, ""
        self.txItemTypesError, self.txNamesWait = nil, false
        -- no keyword means no name was resolved: this read carries no index warning at all
        self.txNamesGaps = nil
        return
    end
    if not ItemNames.ensure() then
        -- loading (or not started until this very call): keep the previous set and the previous
        -- rows, and come back for one read when the index is ready
        self.txNamesWait = true
        return
    end
    local types, err = ItemNames.resolve(query, self.txMatchMode, ItemPicker.universe())
    if types == nil and err == "names_not_ready" then
        self.txNamesWait = true
        return
    end
    self.txNamesWait = false
    self.txNamesRev = tonumber(ItemNames.revision) or 0
    -- what the index could not see when this keyword was resolved
    self.txNamesGaps = self:txNamesGapList()
    if types == nil then
        -- too broad, or an index that cannot answer at all: a refusal of this side's own, so no
        -- request goes out under a condition the page could not apply
        self.txItemTypes, self.txItemTypesKey = nil, ""
        self.txItemTypesError = err or "names_unavailable"
        return
    end
    self.txItemTypesError = nil
    local out, seen = {}, {}
    for _, fullType in ipairs(types) do
        if type(fullType) == "string" and fullType ~= "" and #fullType <= TX_ITEM_BYTES
            and not seen[fullType] then
            seen[fullType] = true
            out[#out + 1] = fullType
        end
    end
    if #out > TX_ITEM_TYPES_MAX then
        -- the server would refuse the request, and cutting the set would answer a question the
        -- admin never asked
        self.txItemTypes, self.txItemTypesKey = nil, ""
        self.txItemTypesError = "item_query_too_broad"
        return
    end
    local key = table.concat(out, "\1")
    if key ~= self.txItemTypesKey then
        -- the condition really changed (a first resolve, or an index that finished loading):
        -- the snapshot on screen answered a different question
        self.txItemTypesKey = key
        self.txF:setPage(1)
        self.txDirty = true
    end
    self.txItemTypes = #out > 0 and out or nil
end

-- Why no request may leave right now -- always a condition of this side, never a server state,
-- and never a claim about what the files hold.
function Page:txBlockReason()
    if self.txNamesWait == true then return "names_loading" end
    if self.txItemTypesError ~= nil then return self.txItemTypesError end
    if self.txQuery ~= nil and #self.txQuery > TX_QUERY_BYTES then return "query_too_long" end
    return nil
end

-- ----- actions (every one of them a read) -----

-- The civil days the two boxes hold, as the range the server will read: "to" means the end of
-- that day, so the exclusive bound is the next midnight. A malformed box is simply not a bound
-- (its placeholder says what it wants).
-- A span handed to show() (a reward day from the reports page or the overview) is asked for as
-- it is, to the millisecond, for as long as the day boxes still read what show() wrote into them:
-- a reward day that crosses this window's midnight would otherwise widen to two whole days.
function Page:txRange()
    local span = self.txSpan
    if span ~= nil and span.sig == self:txDateText() then return span.from, span.to end
    return self.txF:dateRange()
end

-- The two day boxes as typed, one string: what tells a changed range from a changed source.
function Page:txDateText()
    local from, to = self.txF:getDateText()
    return from .. "\1" .. to
end

-- The same span check the server runs, so a typo never costs a round trip: at most 62 days, and
-- the end after the start. A one-sided pair is completed the way the server completes it -- a
-- missing end is tomorrow, a missing start is 62 days before the end.
function Page:txRangeError(from, to)
    local fromText, toText = self.txF:getDateText()
    if (string.find(fromText, "%S") and from == nil)
        or (string.find(toText, "%S") and to == nil) then return true end
    if from == nil and to == nil then return false end
    local stop = to or (math.floor(EC.now() / 86400000) * 86400000 + 86400000)
    local start = from or math.max(0, stop - TX_RANGE_MAX_MS)
    return stop <= start or stop - start > TX_RANGE_MAX_MS
end

-- One read per search / mode / account / item / source / currency / day change. Every condition
-- goes with the request, so the 200-row bound the server applies counts matches of the whole
-- question: nothing is filtered here afterwards. The sent state is cleared when the request
-- leaves -- never when the answer lands -- so a server that refuses is reported once instead of
-- asked again in a loop; the 30 s poll and the refresh chip are what retry.
function Page:requestTransactions()
    local blocked = self:txBlockReason()
    if blocked ~= nil then
        -- the question cannot be asked yet. It stays dirty (an index that finishes loading is
        -- what unblocks it), the rows on screen stay up, and the state is recorded once instead
        -- of every frame.
        if self.txBlockedBy ~= blocked then
            self.txBlockedBy = blocked
            self.owner.message = { text = self:txStatusText("blocked"), error = blocked ~= "names_loading" }
            self:rebuildTxNotes()
            self:updateEnabled()
        end
        return false
    end
    if self.txBlockedBy ~= nil then
        self.txBlockedBy = nil
        self.owner.message = nil
    end
    local from, to = self:txRange()
    if self:txRangeError(from, to) then
        -- A refused range counts as asked for: the same bad pair must not go out every frame.
        -- It is also recorded as the list's state, so the rows are never left reading "loading"
        -- for a request that was never sent.
        self.txDirty = false
        self.txAsked = true
        self.txListError = "invalid_range"
        self.txListTimeout = false
        self.owner.message = { text = tr("Admin_Tx_InvalidRange"), error = true }
        self:rebuildTxNotes()
        self:updateEnabled()
        return false
    end
    local sig = self:txFilterSig()
    local args = { requestId = self.newRequestId() }
    if self.txQuery then args.query = self.txQuery end
    if self.txMatchMode == "exact" then args.matchMode = "exact" end
    if self.txAccount then args.account = self.txAccount end
    if self.txItem then args.item = self.txItem end
    if self.txItemTypes then args.itemTypes = self.txItemTypes end
    if self.txF:getKind() ~= nil then args.group = self.txF:getKind() end
    if self.txCurrency then args.currency = self.txCurrency end
    if self.txAccountClass then args.accountClass = self.txAccountClass end
    if from then args.fromMs = from end
    if to then args.toMs = to end
    if not self.send("admin.transactions", args) then return false end
    self.txRequestId = args.requestId
    -- the conditions this read is asking about: a reply stamps them onto the snapshot, so the
    -- rows on screen always know which question they answered
    self.txReqSig = sig
    -- and what the name index could not see when it was resolved, so the answer to this read
    -- carries the warning that belongs to it and never one from an earlier keyword
    self.txReqGaps = self.txQuery ~= nil and self.txNamesGaps or nil
    self.txAsked = true
    self.txDirty = false
    -- a read that is on its way is not a read that failed: the previous refusal stops being the
    -- state as soon as a new request leaves
    self.txListError = nil
    self.txListTimeout = false
    self:rebuildTxNotes()
    self:updateEnabled()
    return true
end

-- The postings of one transaction, over the window openTxDetail recorded: the window the row
-- was selected from, so both sides read the same day files and a row that is on screen can
-- always be opened -- or, for a jump that named the very instant (a receipt's txId and ts), the
-- single civil day it happened on, which is what makes an old transaction readable at all: 62
-- days is a span a read may cover, not an age beyond which a record stops existing. The window
-- is state and not an argument here, so a retry and a refresh ask the same question again
-- instead of inheriting whichever window happened to be around. Its own command and its own
-- requestId keep it clear of the list read.
function Page:requestTxDetail(txId)
    local args = { txId = txId, requestId = self.newRequestId() }
    if self.txDetailFrom then args.fromMs = self.txDetailFrom end
    if self.txDetailTo then args.toMs = self.txDetailTo end
    if not self.send("admin.transaction", args) then
        self.txDetailRetry = txId   -- held by the cooldown: the controller's tick asks again
        return false
    end
    self.txDetailRequestId = args.requestId
    self.txDetailRetry = nil
    self.txDetailError = nil
    self.txDetailTimeout = false
    self.txDetailAnswered = false
    self:showTxDetail(false)   -- a window already up says "reading" again, and nothing reopens
    self:updateEnabled()
    return true
end

-- A keystroke only arms the clock tick() owns: one command per pause in the typing, never one
-- per key, and only ever the last text. The keyword's item set is resolved on the same pause.
function Page:onTxSearch()
    local raw = string.match(entryText(self.txEntry), "^%s*(.-)%s*$")
    local query = raw ~= "" and raw or nil
    if query == self.txQuery then return end
    self.txQuery = query
    self.txF:setPage(1)
    self.txDirty = true
    self.txNamesDirty = true
    self.txItemTypesError = nil
    self.txQueryAt = EC.now()
    self:rebuildTxNotes()
end

-- Every chip, date box and page click on the shared filter row lands here. The source and the
-- days are the server's own filter and have to be asked for again; the sort and the page belong
-- to this side, so they only rebuild.
function Page:onTxFilterChanged()
    local f = self.txF
    local dates = self:txDateText()
    -- (the bar already put the page back to 1 for a source or a day change)
    if f:getKind() ~= self.txKindSig then
        self.txKindSig = f:getKind()
        self.txDateSig = dates
        self.txDirty = true
        self.txQueryAt = nil   -- a chip is one click, not typing: it goes out on the next frame
    elseif dates ~= self.txDateSig then
        self.txDateSig = dates
        self.txDirty = true
        self.txQueryAt = EC.now()   -- a day is typed: coalesced exactly like the search box
    end
    self:rebuildTransactions()
    self:rebuildTxNotes()
end

-- The compact card's own page chips follow the read gate and the page count.
function Page:updateTxPager()
    local on = self.txReadOn ~= false
    self.txPrevButton:setEnable(on and self.txF.page > 1)
    self.txNextButton:setEnable(on and self.txF.page < self.txF.pages)
end

-- The compact card's own page chips: the same local page the filter row's chips turn.
function Page:onTxPage(button)
    local f = self.txF
    local page = f.page + button.internal
    if page < 1 or page > f.pages then return end
    f:setPage(page)
    self:rebuildTransactions()
    self:updateEnabled()
end

function Page:onTxCurrency(button)
    local id = button.internal ~= "all" and button.internal or nil
    if id == self.txCurrency then return end
    self.txCurrency = id
    for _, b in ipairs(self.txCurButtons) do b.active = b.internal == (id or "all") end
    self.txF:setPage(1)
    self.txDirty = true
    self.txQueryAt = nil
    self:layout()   -- the "more filters" chip counts it
end

-- 'contains' or 'exact', and it is the keyword's mode only: the account and the item are exact
-- by construction, so this never loosens them.
function Page:onTxMatchMode(button)
    local mode = button.internal
    if mode == self.txMatchMode then return end
    self.txMatchMode = mode
    for _, b in ipairs(self.txModeButtons) do b.active = b.internal == mode end
    self.txF:setPage(1)
    self.txDirty = true
    self.txNamesDirty = true
    self.txItemTypesError = nil
    self.txQueryAt = nil
    self:layout()
end

function Page:onTxAccountClass(combo)
    local class = combo:getOptionData(combo.selected)
    if class == "all" then class = nil end
    if class == self.txAccountClass then return end
    self.txAccountClass = class
    self.txF:setPage(1)
    self.txDirty = true
    self.txQueryAt = nil
    self:layout()
end

-- ----- the exact account -----

-- A picked candidate, and only a picked candidate, sets the account: the box the picker owns is
-- a way to find a name, not the condition itself. So a longer username typed over a shorter one
-- never quietly changes which account the page is reading, and a keyword typed afterwards never
-- changes it either.
function Page:onAccountPicked(entry)
    local name = type(entry) == "table" and entry.username or entry
    if type(name) ~= "string" or name == "" or #name > TX_ACCOUNT_BYTES then return end
    self.txAccountPicker:setText(name)
    if self.txAccount == name then return end
    self.txAccount = name
    self.txF:setPage(1)
    self.txDirty = true
    self.txQueryAt = nil
    self:layout()
end

function Page:onTxAccountClear()
    self.txAccountPicker:setText("")
    self.txAccountPicker:close()
    if self.txAccount == nil then
        self:layout()
        return
    end
    self.txAccount = nil
    self.txF:setPage(1)
    self.txDirty = true
    self.txQueryAt = nil
    self:layout()
end

-- ----- the exact item -----

-- The whole item universe this server loaded, the same policy the shop page picks a SKU with: an
-- admin looking for money that moved for an item has to be able to name any item, including the
-- ones no SKU sells.
function Page:onTxItemPick()
    self.txEntry:unfocus()
    self.txAccountPicker:close()
    U.framework.DatePicker.close(self)
    closeCombo(self.txAccountCombo)
    self.itemPicker:open()
    self:layout()
    if C.Keyboard and C.Keyboard.invalidate then pcall(C.Keyboard.invalidate, self.owner.owner) end
end

function Page:onItemPicked(record)
    local fullType = type(record) == "table" and record.fullType or nil
    if type(fullType) ~= "string" or fullType == "" or #fullType > TX_ITEM_BYTES then
        self:layout()
        return
    end
    if self.txItem ~= fullType then
        self.txItem = fullType
        self.txF:setPage(1)
        self.txDirty = true
        self.txQueryAt = nil
    end
    self:layout()
    if C.Keyboard and C.Keyboard.invalidate then pcall(C.Keyboard.invalidate, self.owner.owner) end
end

function Page:onItemPickCancelled()
    self:layout()
    if C.Keyboard and C.Keyboard.invalidate then pcall(C.Keyboard.invalidate, self.owner.owner) end
end

function Page:onTxItemClear()
    if self.txItem == nil then return end
    self.txItem = nil
    self.txF:setPage(1)
    self.txDirty = true
    self.txQueryAt = nil
    self:layout()
end

function Page:onTxFilters()
    closeCombo(self.txAccountCombo)
    self.txAccountPicker:close()
    self.txEntry:unfocus()
    self.txF:blur()   -- the day boxes and their calendar
    self.txFiltersOpen = not self.txFiltersOpen
    -- the sheet opens at its top: an offset left over from the last time it was open would hide
    -- the first conditions behind a scroll the admin never made
    self.scrollOffset = 0
    self:layout()
    if C.Keyboard then C.Keyboard.invalidate(self.owner.owner) end
end

-- The advanced conditions open and close under their chip. Closing them keeps every one that is
-- set (the chip counts them); a row that is folded away keeps neither focus nor a popup.
function Page:onTxMore()
    closeCombo(self.txAccountCombo)
    self.txAccountPicker:close()
    self.txAdvOpen = not self.txAdvOpen
    self:layout()
    if C.Keyboard and C.Keyboard.invalidate then pcall(C.Keyboard.invalidate, self.owner.owner) end
end

-- How many advanced conditions narrow the read right now: the "more filters" chip shows the
-- count and lights up, so a folded condition never narrows the list unseen.
function Page:updateTxMore()
    local n = (self.txAccount ~= nil and 1 or 0) + (self.txItem ~= nil and 1 or 0)
        + (self.txCurrency ~= nil and 1 or 0) + (self.txAccountClass ~= nil and 1 or 0)
        + ((self.txMatchMode or "contains") ~= "contains" and 1 or 0)
    local b = self.txMoreButton
    b.fullTitle = n > 0 and getText(T .. "Admin_Tx_MoreCount", tostring(n)) or tr("Admin_Tx_More")
    b.active = n > 0
end

-- The standing notes (what a row is, the range rule, where the advanced conditions are) and
-- the read's full status -- every MOD the name index could not read included -- as a card of
-- sections in the shared detail window; Copy still hands over the plain text whole.
function Page:onTxHelp()
    Detail.open(self, "tx:help", tr("Admin_Tx_Title"), self.txNotesText or "", nil, self.txNotesCard)
end

-- The body of a row reads: the pick is held by tx id, so a page turn or a fresh read still
-- points at the transaction being described, and the record opens in the shared window. Picking
-- the same row again re-opens a window the admin dismissed -- a window that can be closed has to
-- be one that can be opened again.
function Page:onTxSelect(item)
    local id = (type(item) == "table" and type(item.txId) == "string" and item.txId ~= "")
        and item.txId or nil
    if id == nil then
        self.txSelectedTx, self.txSelected = nil, nil
        self:layout()
        return
    end
    self.txSelectedTx = id
    self.txSelected = self:txEntryById(id)
    self:openTxDetail(id, self.txFromMs, self.txToMs)
    self:layout()
end

-- One transaction in the window: the summary the snapshot already carries is readable at once,
-- and the whole record is asked for over the window the row was read from (or the single civil
-- day a jump named), so both sides read the same day files and a row that is on screen can
-- always be opened. The window is recorded before the read leaves, so every later retry of this
-- record asks over the same days; a record already read for this very id is shown again without
-- a second command, and the refresh chip is what re-reads it.
function Page:openTxDetail(txId, fromMs, toMs)
    if type(txId) ~= "string" or txId == "" then return end
    self.txDetailEntry = self:txEntryById(txId)
    self.txDetailSummary = self:txSummaryText(self.txDetailEntry)
    if self.txDetailTx ~= txId or self.txDetailFrom ~= fromMs or self.txDetailTo ~= toMs then
        self.txDetailTx = txId
        self.txDetailFrom, self.txDetailTo = fromMs, toMs
        self.txDetail = nil
        self.txDetailText = nil
        self.txDetailError = nil
        self.txDetailTimeout = false
        self.txDetailAnswered = false
        self:requestTxDetail(txId)
    end
    self:showTxDetail(true)
end

-- What the window says about this transaction: the state of the record read, then the record
-- itself once it has landed, or the summary of the row until then (the record holds every field
-- of the summary, and the summary's own header says the record is still on its way). `open` is
-- the explicit gesture (a pick) and is the only thing that may put the window back on screen: an
-- answer that came back after the admin closed it updates nothing and revives nothing (D.update
-- says so, and is believed).
function Page:showTxDetail(open)
    local id = self.txDetailTx
    if id == nil then return false end
    if open == true and not self:getIsVisible() then
        -- the jump from another tab sets the record up before the controller has switched to
        -- this page: a window opened over a page that is not on screen yet would close itself on
        -- the very next frame, so it waits for setVisible
        self.txDetailOpenPending = true
        return false
    end
    local key = "tx:" .. id
    local title = getText(T .. "Admin_Tx_Id", id)
    local state = self:txDetailStatus()
    local body = self:txDetailNoteText(state)
    local more = self.txDetailText or self.txDetailSummary
    if more ~= nil then body = body .. "\n\n" .. more end
    local c = self:txCard(id, state)
    if open == true then
        self.txDetailOpenPending = nil
        -- the shared window calls the previous record's close when it switches to this one: that
        -- call names its own id and leaves the record just opened alone
        return Detail.open(self, key, title, body, function() self:onTxDetailClosed(id) end, c) ~= nil
    end
    return Detail.update(self, key, title, body, c)
end

-- The record as a card: the kind and the item on top, the directed amount and the time as the
-- hero, every posting as one flow row (who, what it did, how much, the balance before and after),
-- the shortcuts back into this list, and every identifier in the technical block (open: this is
-- the admin's view). Until the record lands the row's summary fills what it can, and a jump
-- straight to an id with neither says only what the read is doing.
function Page:txCard(id, state)
    local d = self.txDetail
    local e = self.txDetailEntry
    local note = state ~= "ready" and self:txDetailNoteText(state) or nil
    local out = { source = tr("Admin_Tx_Title"), sourceIcon = "transactions", techOpen = true,
        actionsLeft = true, note = note }
    local src = d or e
    if type(src) ~= "table" then
        out.iconKey = "transactions"
        out.name = getText(T .. "Admin_Tx_Id", id)
        out.tech = { { label = tr("Admin_Tx_Field_Id"), value = id } }
        return out
    end
    local sep = tr("TxCard_Sep")
    local kind = tostring(src.kind or "?")
    local item = (type(src.item) == "string" and src.item ~= "") and src.item or nil
    if item ~= nil then out.item = item else out.iconKey = "transactions" end
    out.name = txHeadText(src)
    local sub
    if kind == "exchange_deposit" then
        -- the head already says external deposit: the line names only which source
        sub = getText(T .. "Admin_Tx_Source", txSourceName(src))
    else
        sub = getText(T .. "Admin_Tx_Source", txGroupText(src.group))
        if type(src.sourceMod) == "string" and src.sourceMod ~= "" then sub = sub .. sep .. txSourceName(src) end
    end
    if type(src.actor) == "string" and src.actor ~= "" then
        sub = sub .. sep .. getText(T .. "TxCard_Actor", U.actorText(src.actor))
    end
    out.sub = sub
    -- the record carries the summary's fields; the row's own flow covers a record from an older
    -- reply shape
    local flow = type(src.flow) == "table" and src.flow or (e and e.flow)
    local value, token, _, cur = flowAmount(flow, self.txSnapCur)
    if value == nil then
        cur = flowCurrency(src.amounts, self.txSnapCur)
        value = cur ~= nil and amountText(tonumber(src.amounts[cur]) or 0) or "-"
        token = "text"
    end
    out.hero = { value = value, token = token, coin = cur,
        unit = (cur ~= nil and (currencyName(cur) .. sep) or "") .. stampText(src.ts, self.offsetMin),
        strike = src.rolledBack == true }
    if src.rolledBack == true then
        out.chips = { { value = tr("Wallet_RolledBack"), token = "warn", dot = true } }
    end
    out.flow = self:txFlowRows(d, kind)
    local rows = {}
    local reason = d and reasonText(d.reasonCode, d.reasonText) or nil
    if reason ~= nil then rows[#rows + 1] = { label = tr("Admin_Tx_Field_Reason"), value = reason } end
    if type(src.category) == "string" and src.category ~= "" then
        rows[#rows + 1] = { label = tr("Admin_Tx_Field_Category"), value = U.categoryText(src.category) }
    end
    -- until the postings land, the accounts the row named stand in for them
    if out.flow == nil then rows[#rows + 1] = { label = tr("Admin_Tx_Account"), value = txAccountsText(src.accounts) } end
    out.rows = rows
    out.actions = self:txCardActions(src, item)
    out.tech = self:txCardTech(src, id)
    return out
end

-- Every posting of the record as one flow row; nil until the record has landed.
function Page:txFlowRows(d, kind)
    local postings = d and type(d.postings) == "table" and d.postings or nil
    if postings == nil or #postings == 0 then return nil end
    local multi, first = false, nil
    for _, p in ipairs(postings) do
        if type(p) == "table" then
            first = first or p.currency
            if p.currency ~= first then multi = true end
        end
    end
    local rows = {}
    for _, p in ipairs(postings) do
        if type(p) == "table" then
            local amount = tonumber(p.amount) or 0
            local delta = signedText(amount)
            if multi and type(p.currency) == "string" then delta = delta .. " " .. currencyName(p.currency) end
            local reserved = p.bucket == "reserved"
            local a = tonumber(reserved and p.reservedBefore or p.availableBefore)
            local b = tonumber(reserved and p.reservedAfter or p.availableAfter)
            local note = nil
            if a ~= nil or b ~= nil then
                note = getText(T .. "TxCard_BeforeAfter", a and amountText(a) or "-", b and amountText(b) or "-")
            end
            rows[#rows + 1] = { name = accountName(p.account), role = postingRole(kind, postings, p, amount),
                delta = delta, token = amount > 0 and "positive" or (amount < 0 and "negative" or "text"),
                note = note }
        end
    end
    return rows
end

-- The shortcuts back into this list: each player account of the transaction, and its item.
-- They narrow the list on top of the conditions it is reading with (this transaction already
-- matches them), through the page's own account and item conditions.
function Page:txCardActions(src, item)
    local actions = {}
    local seen = {}
    for _, account in ipairs(type(src.accounts) == "table" and src.accounts or {}) do
        if #actions < 4 and type(account) == "string" and not seen[account] and #account <= TX_ACCOUNT_BYTES
            and EC.accountClass(account) == "player" then
            seen[account] = true
            actions[#actions + 1] = { id = "account:" .. account, label = getText(T .. "TxCard_OnlyAccount", account),
                run = function() self:onTxOnlyAccount(account) end }
        end
    end
    if item ~= nil and #item <= TX_ITEM_BYTES then
        actions[#actions + 1] = { id = "item", label = getText(T .. "TxCard_OnlyItem", itemName(item)),
            run = function() self:onTxOnlyItem(item) end }
    end
    return #actions > 0 and actions or nil
end

-- Every identifier the record (or, until it lands, the row) carries.
function Page:txCardTech(src, id)
    local tech = {}
    local function add(label, value) tech[#tech + 1] = { label = label, value = value } end
    add(tr("Admin_Tx_Field_Id"), tostring(src.txId or id))
    if type(src.epoch) == "string" or src.seq ~= nil then
        add(tr("Admin_Tx_Field_Event"), getText(T .. "TxCard_Event", tostring(src.epoch or "-"), tostring(src.seq or "-")))
    end
    if type(src.requestId) == "string" and src.requestId ~= "" then add(tr("Admin_Tx_Field_Request"), src.requestId) end
    local ref = src.ref
    if type(ref) == "table" and (ref.id ~= nil or ref.type ~= nil) then
        local refId = tostring(ref.id or "-")
        add(tr("Admin_Tx_Field_Ref"), getTextOrNull(T .. "Admin_Tx_RefType_" .. tostring(ref.type), refId)
            or getText(T .. "Admin_Tx_Pair", U.unknownText("tx ref type", ref.type), refId))
    end
    for _, key in ipairs(TX_REF_KEYS) do
        if src[key] ~= nil then add(tr("Admin_Tx_Field_Ref"), getText(T .. "Admin_Tx_Ref_" .. key, tostring(src[key]))) end
    end
    if type(src.reasonCode) == "string" and src.reasonCode ~= "" then add(tr("TxCard_ReasonCode"), src.reasonCode) end
    if type(src.sku) == "string" and src.sku ~= "" then add(tr("Admin_Tx_Field_Sku"), src.sku) end
    if type(src.item) == "string" and src.item ~= "" then add(tr("Detail_ItemCode"), src.item) end
    -- a deposit's sourceMod is its source's id, not an integration's (the card names the source)
    if type(src.sourceMod) == "string" and src.sourceMod ~= "" then
        add(tr(src.kind == "exchange_deposit" and "Admin_Tx_Field_Origin" or "Admin_Tx_Field_Mod"), src.sourceMod)
    end
    return tech
end

-- "Only Alice's money flow": the exact account condition, set the way the picker sets it; the
-- advanced row opens so the condition that now narrows the list is on screen.
function Page:onTxOnlyAccount(account)
    self.txAdvOpen = true
    self:onAccountPicked(account)
    self:layout()
    if C.Keyboard and C.Keyboard.invalidate then pcall(C.Keyboard.invalidate, self.owner.owner) end
end

-- "Only this item": the exact item condition, set the way the item picker sets it.
function Page:onTxOnlyItem(fullType)
    self.txAdvOpen = true
    self:onItemPicked({ fullType = fullType })
end

-- The window closed (its own chip, Escape, the page hid, or another owner took it over). The
-- pick is left exactly as it is: the row the admin was reading is still the row they were
-- reading, and picking it again opens the record once more.
function Page:onTxDetailClosed(id)
    if id ~= self.txDetailTx then return end
    self.txDetailSummary = nil
    self.txDetailEntry = nil
end

-- Everything the *record* read learned, dropped, and the window with it. The selection is not
-- part of it: the list keeps the row picked and every condition it was reading with.
function Page:clearTxDetail()
    self.txDetailTx = nil
    self.txDetail = nil
    self.txDetailText = nil
    self.txDetailSummary = nil
    self.txDetailEntry = nil
    self.txDetailError = nil
    self.txDetailTimeout = false
    self.txDetailAnswered = false
    self.txDetailRetry = nil
    self.txDetailFrom, self.txDetailTo = nil, nil
    self.txDetailOpenPending = nil
    Detail.close(self)
end

-- Ask the list read again. The failure flags are cleared by the send itself, so a refusal that
-- is still on screen cannot outlive the request that replaces it.
function Page:onTxRetry()
    self.owner.message = nil
    self.txDirty = true
    self.txQueryAt = nil
    if self.txQuery ~= nil and self.txItemTypesError ~= nil then
        -- the keyword's item set is what refused: ask the index again before the server
        self.txNamesDirty = true
        self.txItemTypesError = nil
        self:resolveItemTypes()
    end
    if not self:requestTransactions() then self:rebuildTxNotes() end
    self:layout()
end

-- Every filter the server reads with, back to its default, as one request: the keyword and its
-- mode, the exact account, the exact item, the source, the currency, the account class and both
-- days. The sort and the page belong to this side and are reset with them, so the list reads
-- exactly like a page that was just opened.
function Page:onTxClear()
    local f = self.txF
    -- the source, both days, the page and the sort (one sortable column on this page, so the
    -- direction is the whole of it: back to "newest first", the state a freshly opened page has)
    f:reset(true)
    setEntryText(self.txEntry, "")
    U.framework.DatePicker.close(self)
    self.txQuery = nil
    self.txMatchMode = "contains"
    for _, b in ipairs(self.txModeButtons) do b.active = b.internal == "contains" end
    self.txAccount = nil
    self.txAccountPicker:setText("")
    self.txAccountPicker:close()
    self.txItem = nil
    self.txNamesDirty = true
    self.txItemTypes, self.txItemTypesKey = nil, ""
    self.txItemTypesError, self.txNamesWait = nil, false
    self.txCurrency = nil
    for _, b in ipairs(self.txCurButtons) do b.active = b.internal == "all" end
    self.txAccountClass = nil
    if self.txAccountCombo then
        closeCombo(self.txAccountCombo)
        self.txAccountCombo:setSelectedData("all")
    end
    self.txKindSig = f:getKind()
    self.txDateSig = self:txDateText()
    self.owner.message = nil
    -- a refusal that is still on screen must not survive the click that replaces the question
    self.txListError = nil
    self.txListTimeout = false
    self.txBlockedBy = nil
    self.txDirty = true
    -- a chip, not typing: exactly one request goes out on the next frame, and the debounce clock
    -- is cleared so a half-typed day cannot queue a second one behind it
    self.txQueryAt = nil
    self:layout()
end

-- The jump every other page takes into the money view. `filters` is a table and only a table:
--   account   an exact username (a receipt, a lookup, a listing owner)
--   item      an exact fullType (the shop's own lookup)
--   query     free text, the caller's own stable value
--   txId + ts one committed transaction: the days are set to the single civil day it happened
--             on, and its whole record opens straight away
--   fromMs / toMs  a span in ms, toMs exclusive (the reports page's day, in this window's zone):
--             the day boxes read the first and the last civil day it covers
-- The filter is set before the tab switch, so the page's first read is already the filtered one
-- instead of a full read followed a frame later by the real one. The controller calls this and
-- then switches the tab itself.
--
-- Everything the caller did NOT name goes back to its default -- the source stays as asked, but
-- the currency, the account class, the match mode and (without a ts or a span) the days are cleared --
-- because a shortcut asks a fresh question: leaving last week's range or another currency on
-- would answer a different one and say nothing about it.
function Page:show(group, filters)
    filters = type(filters) == "table" and filters or {}
    local f = self.txF
    f:setKind((group ~= nil and group ~= "all") and group or nil, true)
    self.txKindSig = f:getKind()
    local q = string.match(tostring(filters.query or ""), "^%s*(.-)%s*$") or ""
    -- the query is set before the box is written, so the box's own change hook (which compares
    -- against this very field) cannot mistake the caller's value for typing and delay the first
    -- read behind the debounce
    self.txQuery = q ~= "" and q or nil
    setEntryText(self.txEntry, q)
    self.txMatchMode = "contains"
    for _, b in ipairs(self.txModeButtons) do b.active = b.internal == "contains" end
    self.txNamesDirty = true
    self.txItemTypes, self.txItemTypesKey = nil, ""
    self.txItemTypesError, self.txNamesWait = nil, false
    local account = filters.account
    account = (type(account) == "string" and account ~= "" and #account <= TX_ACCOUNT_BYTES)
        and account or nil
    self.txAccount = account
    self.txAccountPicker:setText(account or "")
    self.txAccountPicker:close()
    local item = filters.item
    self.txItem = (type(item) == "string" and item ~= "" and #item <= TX_ITEM_BYTES) and item or nil
    self.itemPicker:close()
    self.offsetMin = self.owner.offsetMin
    local txId = (type(filters.txId) == "string" and filters.txId ~= "") and filters.txId or nil
    local ts = tonumber(filters.ts)
    local day = (txId ~= nil and ts ~= nil) and dateText(ts, self.offsetMin) or ""
    local fromDay, toDay = day, day
    if day == "" then
        local fromMs, toMs = tonumber(filters.fromMs), tonumber(filters.toMs)
        if fromMs ~= nil then fromDay = dateText(fromMs, self.offsetMin) end
        if toMs ~= nil and (fromMs == nil or toMs > fromMs) then toDay = dateText(toMs - 1, self.offsetMin) end
    end
    f:setDateText(fromDay, toDay, true)
    U.framework.DatePicker.close(self)
    self.txDateSig = self:txDateText()
    local spanFrom, spanTo = tonumber(filters.fromMs), tonumber(filters.toMs)
    self.txSpan = (day == "" and spanFrom ~= nil and spanTo ~= nil and spanTo > spanFrom)
        and { from = spanFrom, to = spanTo, sig = self.txDateSig } or nil
    self.txCurrency = nil
    for _, b in ipairs(self.txCurButtons) do b.active = b.internal == "all" end
    self.txAccountClass = nil
    if self.txAccountCombo then
        closeCombo(self.txAccountCombo)
        self.txAccountCombo:setSelectedData("all")
    end
    -- a refusal still on screen belongs to the question that was just replaced
    self.txListError = nil
    self.txListTimeout = false
    self.txBlockedBy = nil
    self.txDirty = true
    self.txQueryAt = nil
    self:clearTxDetail()
    -- the named row is the picked row, and its record opens straight away
    self.txSelectedTx = txId
    self.txSelected = nil
    self.txFiltersOpen = false
    -- an exact account or item is an advanced condition: the jump shows the row that holds it
    if self.txAccount ~= nil or self.txItem ~= nil then self.txAdvOpen = true end
    self:rebuildTransactions()
    if txId ~= nil then
        local from = day ~= "" and U.framework.Date.dayStart(day, self.offsetMin) or nil
        self:openTxDetail(txId, from, from and (from + 86400000) or nil)
    end
end

-- ----- modal state (what this page puts over itself) -----

-- The item overlay eats the whole page while it is up; the account picker's candidate list does
-- not (it is a drop-down over one row), so it is never a modal state -- only an Escape target.
function Page:isModal()
    return self.itemPicker:isOpen()
end

function Page:onEscape()
    if self.itemPicker:isOpen() then
        self.itemPicker:cancel()
        self:layout()
        return true
    end
    -- the candidate list folds first, and the window behind it is left alone
    if self.txAccountPicker:isOpen() then
        self.txAccountPicker:close()
        if C.Keyboard and C.Keyboard.invalidate then pcall(C.Keyboard.invalidate, self.owner.owner) end
        return true
    end
    return false
end

-- ----- keyboard targets (C.Keyboard walks these; this page owns no key dispatch) -----

-- The controls of the money view that is open, in the order a keyboard should reach them: the
-- keyword and the shared row, the action chips (more filters and help among them), the advanced
-- conditions while they are open, then the list. The controller answers with an empty table
-- while another sub page is up, so the root only ever offers what is on screen.
function Page:keyboardTargets()
    if self.itemPicker:isOpen() then return self.itemPicker:keyboardTargets() end
    local out = {}
    local function add(kind, label, control, controls)
        out[#out + 1] = { kind = kind, label = label, control = control, controls = controls }
    end
    local function group(label, buttons)
        local shown = {}
        for _, b in ipairs(buttons) do
            if b:getIsVisible() then shown[#shown + 1] = b end
        end
        if #shown > 0 then add("group", label, nil, shown) end
    end
    local f = self.txF
    -- the sheet's viewport, while the conditions do not fit it whole: Home / End / PageUp /
    -- PageDown move it, and the rows that were off it come back onto this list as they arrive
    if self.txFiltersOpen == true and self:maxScrollOffset() > 0 then
        out[#out + 1] = { kind = "scroll", label = tr("Admin_Tx_Filters"), control = self,
            focusable = false }
    end
    out[#out + 1] = { kind = "entry", label = tr("Admin_Tx_SearchLabel"), control = self.txEntry._entry,
        frame = self.txEntry }
    -- the shared row: the source (dropdown or chips), the days (chip or boxes with their calendar
    -- buttons), the sort and the page chips (UI.FilterBar); the compact card's own page chips
    f:appendTargets(out)
    group(tr("Filter_PageNav"), { self.txPrevButton, self.txNextButton })
    group(tr("Admin_Tx_Actions"), self.txActionButtons)
    -- the advanced conditions, in the order they are drawn
    if self.txAccountClearButton:getIsVisible() then
        for _, desc in ipairs(self.txAccountPicker:keyboardTargets()) do out[#out + 1] = desc end
    end
    group(tr("Admin_Tx_AccountExact"), { self.txAccountClearButton })
    group(tr("Admin_Tx_Item"), { self.txItemButton, self.txItemClearButton })
    group(tr("Admin_Tx_Currency"), self.txCurButtons)
    group(tr("Admin_Tx_Match"), self.txModeButtons)
    if self.txAccountCombo:getIsVisible() then
        add("combo", tr("Admin_Tx_AccountClass"), self.txAccountCombo)
    end
    add("list", tr("Admin_Tx_Title"), self.txList)
    return out
end

-- ----- transport -----

-- Does this reply still belong to a read this page has open? Asked by the controller for every
-- command before it frees the shared slot, and answered without touching a single field: a stale
-- reply must not release the slot owned by a newer read. Three commands are this page's --
-- admin.transactions, admin.transaction, and the account picker's admin.players.
function Page:matchesReply(kind, args)
    -- the candidate read is the picker's: it answers by its own requestId and context, without
    -- consuming the reply. A players answer this page never asked for must not release the slot
    -- the player page (or a newer candidate read) is holding, so this is asked before the
    -- requestId shortcut below -- a players reply with no requestId is nobody's.
    if kind == "players" then return self.txAccountPicker:owns(args) == true end
    if args.requestId == nil then return true end
    local expected
    if kind == "transactions" then expected = self.txRequestId
    elseif kind == "transaction" then expected = self.txDetailRequestId
    else return true end
    return expected == nil or args.requestId == expected
end

-- The account picker's own read. The controller routes an admin.players reply here by its
-- context, and the picker answers whether it was the one asking: nothing about the list read or
-- the player page is touched either way.
function Page:onPlayersReply(args)
    local picker = self.txAccountPicker
    if picker == nil then return false end
    return picker:onReply(args) == true
end

-- The server says the money view changed. A notification is not a snapshot: the page only marks
-- itself for one read (the visible page takes it on the next tick, through the same debounce and
-- in-flight gate), and it never drops what is on screen.
function Page:onViewChanged(scope)
    if scope ~= "transactions" then return end
    self.txDirty = true
    self.txQueryAt = nil
end

function Page:onReply(kind, args)
    if kind == "transactions" then
        -- matched against the request that is still open: an answer to a search the admin has
        -- already moved on from never lands, even when its own pending flag was cleared by a
        -- timeout first. A refusal is recorded as a refusal -- the rows that are up stay up and
        -- are labelled as the previous conditions, so a busy or unreadable server never reads as
        -- "this server has no money flow" and never reads as "still loading" either.
        if args.requestId ~= nil and self.txRequestId ~= nil and args.requestId ~= self.txRequestId then return end
        if args.error ~= nil then
            self.txListError = args.error
            self.txListTimeout = false
            self.owner.message = { text = self:txStatusText("error"), error = true }
            self:layout()
            return
        end
        if type(args.entries) ~= "table" then return end
        -- the reply is oldest first: every row remembers its place, which is what the "time"
        -- sort reads, so the page reverses exactly
        for i, e in ipairs(args.entries) do
            if type(e) == "table" then e.ord = i end
        end
        self.transactions = args
        self.updatedAt = EC.now()
        self.txListError = nil
        self.txListTimeout = false
        -- the conditions this snapshot answers; the row's current state is compared against it,
        -- so rows read under an older filter are labelled instead of passed off as the answer
        self.txSnapSig = self.txReqSig
        -- the same for the index gaps: the rows below answer a question that was asked with an
        -- incomplete set of names, and they say so
        self.txSnapGaps = self.txReqGaps
        -- the range the server actually read; the detail read quotes it back so both sides look
        -- in the same files
        self.txFromMs = tonumber(args.fromMs)
        self.txToMs = tonumber(args.toMs)
        -- the currency this snapshot was narrowed to: its rows and its totals speak in that one
        self.txSnapCur = (type(args.currency) == "string" and args.currency ~= "") and args.currency or nil
        -- the picked row either survives this answer or it is not in it: a summary of a
        -- transaction the current conditions do not return would describe nothing on screen
        self:syncSelection()
        self.owner.message = nil
        self:layout()
    elseif kind == "transaction" then
        if args.requestId ~= nil and self.txDetailRequestId ~= nil and args.requestId ~= self.txDetailRequestId then return end
        if args.txId ~= nil and self.txDetailTx ~= nil and tostring(args.txId) ~= self.txDetailTx then return end
        if args.error ~= nil then
            self.txDetailError = args.error
            self.txDetailTimeout = false
            self.txDetailAnswered = false
            self.owner.message = { text = self:txDetailNoteText("error"), error = true }
            self:showTxDetail(false)
            self:updateEnabled()
            return
        end
        local entries = type(args.entries) == "table" and args.entries or {}
        -- an empty answer is an answer: the id is not in the files the range covers. A read that
        -- never came back is a different thing and is never folded into this one.
        self.txDetail = type(entries[1]) == "table" and entries[1] or nil
        self.txDetailError = nil
        self.txDetailTimeout = false
        self.txDetailAnswered = true
        self.txDetailText = self:txRecordText(self.txDetail)
        -- a window the admin closed while this read was out stays closed
        self:showTxDetail(false)
    else
        return
    end
    self:updateEnabled()
end

-- The controller keeps the shared command timeout and its footer line; the page keeps what the
-- two money reads say about themselves. Neither read drops the rows that are up.
function Page:onTimeout(command)
    if command == "admin.transaction" then
        -- the answer is never coming. This is *not* "the transaction does not exist": the window
        -- says timed out, and picking the row again (or the refresh chip) asks once more.
        self.txDetailRetry = nil
        self.txDetailTimeout = true
        self.txDetailAnswered = false
        self:showTxDetail(false)
    elseif command == "admin.transactions" then
        -- the rows that are up stay up; the status line says the read timed out, and the retry
        -- chip is what asks again (a dead server is never hammered by the debounce)
        self.txListTimeout = true
        self:rebuildTxNotes()
    elseif command == "admin.players" then
        -- the candidate read the account picker owns: it drops its own in-flight bookkeeping and
        -- asks again on the next pause. The account already picked is untouched.
        self.txAccountPicker:onTimeout()
    end
end

-- ----- data normalisation (data or geometry changes only) -----

-- One transaction: "kind  item xN" over "payer -> payee, tax N" with the time on the right, and
-- the amount with its direction on the right of the head (players trading with each other, money
-- into or out of the players' side). The tx id is the record's and the search's, never the row's.
-- A reply without the flow fields (an older server) keeps the moved amount and the account list.
-- The row carries no control at all -- picking it is what opens the record -- so every pixel of
-- the width is text.
function Page:transactionRow(e, lh, width)
    local sep = tr("TxCard_Sep")
    local amountLabel, amountToken, amountIcon, cur = flowAmount(e.flow, self.txSnapCur)
    if amountLabel ~= nil then
        -- a read over every currency names the one this amount is in
        if self.txSnapCur == nil and #EC.CURRENCY_ORDER > 1 then amountLabel = amountLabel .. " " .. currencyName(cur) end
    else
        amountLabel = txAmountText(e.amounts)
        amountToken = type(e.flow) == "table" and "text" or nil
    end
    local meta = txPartiesText(e)
    if meta == nil and type(e.accounts) == "table" and #e.accounts > 0 then
        meta = tr("Admin_Tx_Account") .. " " .. txAccountsText(e.accounts)
    end
    local fee = txFeeText(e, cur or self.txSnapCur)
    if fee ~= nil then meta = meta ~= nil and (meta .. sep .. fee) or fee end
    if e.kind == "exchange_deposit" or (type(e.sourceMod) == "string" and e.sourceMod ~= "") then
        local src = getText(T .. "Admin_Tx_Source", txSourceName(e))
        meta = meta ~= nil and (meta .. sep .. src) or src
    end
    local rolled = e.rolledBack == true
    local rolledLabel = rolled and tr("Wallet_RolledBack") or nil
    local metaRight = stampText(e.ts, self.offsetMin)
    local right = math.max(60, width - PAD)
    local iconW = amountIcon ~= nil and (math.min(16, fontH.small) + 4) or 0
    local headW = math.max(0, right - textWidth(amountLabel) - iconW - PAD * 2)
    -- the time and the rolled-back label share the right end of the second line (the cell draws
    -- the label instead of the time on a rolled-back row)
    local metaW = math.max(0, right - textWidth(rolled and rolledLabel or metaRight) - PAD * 2)
    local item = {
        txId = tostring(e.txId or ""),
        line1Y = 5, line2Y = 5 + lh, amountRight = right, amountLabel = amountLabel,
        amountToken = amountToken, amountIcon = amountIcon, metaRight = metaRight,
        rolled = rolled, rolledLabel = rolledLabel,
        headText = fitText(txHeadText(e), headW), metaText = fitText(meta or "", metaW),
    }
    item.headW = textWidth(item.headText)
    return item
end

-- The page the server last sent, turned into one local page over the shared filter row. The
-- reply is oldest first (the server reads the event files forward) and every entry was tagged
-- with its position when it landed, so "time, newest first" is exactly that reversal -- two
-- transactions inside the same second included. Source and date filters belong to the server;
-- sorting an older snapshot while the next read is pending or failed must not filter it away.
function Page:rebuildTransactions()
    self.txSources = C.exchangeSources   -- deposit rows spell their source by name
    local f = self.txF
    local snap = self.transactions
    local src = (snap and type(snap.entries) == "table") and snap.entries or {}
    local picked = f:apply(src)   -- the sort and the page only: source and days are the server's
    -- the compact card's page chips follow the page count the apply just learned
    self:updateTxPager()
    local rows = {}
    local width = math.max(120, self.txList.width - 12)   -- 12 = the scrollbar gutter
    local lh = lineH()
    local selected = nil
    for _, e in ipairs(picked) do
        if type(e) == "table" then
            rows[#rows + 1] = self:transactionRow(e, lh, width)
            -- the pick follows the transaction, not the row number: a page turn or a fresh read
            -- keeps the highlight on the very transaction the window is describing
            if self.txSelectedTx ~= nil and rows[#rows].txId == self.txSelectedTx then selected = #rows end
        end
    end
    self.txRows = rows
    self.txList:setItems(rows)
    self.txList:setSelectedIndex(selected)
end

-- One entry of the snapshot by its transaction id: what the window's summary reads. The
-- snapshot is at most 200 rows and this runs on a pick, never per frame.
function Page:txEntryById(txId)
    local snap = self.transactions
    local src = (snap and type(snap.entries) == "table") and snap.entries or {}
    for _, e in ipairs(src) do
        if type(e) == "table" and tostring(e.txId or "") == txId then return e end
    end
    return nil
end

-- A new snapshot either still holds the picked transaction or it does not. It is re-read by id
-- (the row objects are rebuilt every time) and dropped when the new conditions do not return
-- it; the layout that follows the reply is what re-writes the summary band.
function Page:syncSelection()
    if self.txSelectedTx == nil then return end
    local entry = self:txEntryById(self.txSelectedTx)
    if entry == nil then
        self.txSelectedTx = nil
        self.txSelected = nil
    else
        self.txSelected = entry
    end
end

-- The filter the snapshot on screen was read with. Comparing it against the row's current
-- state is what tells an old answer apart from the answer to the question being asked now: the
-- resolved item set is part of it, so an index that finished loading between two reads makes the
-- rows say so instead of passing for the new answer.
function Page:txFilterSig()
    local f = self.txF
    return tostring(self.txQuery or "") .. "\1" .. tostring(f:getKind() or "all")
        .. "\1" .. tostring(self.txCurrency or "") .. "\1" .. tostring(self.txAccountClass or "")
        .. "\1" .. self:txDateText()
        .. "\1" .. tostring(self.txMatchMode) .. "\1" .. tostring(self.txAccount or "")
        .. "\1" .. tostring(self.txItem or "") .. "\1" .. tostring(self.txItemTypesKey or "")
end

function Page:txStale()
    if self.transactions == nil then return false end
    return self.txSnapSig ~= self:txFilterSig()
end

-- What the list is showing, as exactly one state. Read off the snapshot and the read flags, not
-- off the row count alone: a read that failed before any snapshot arrived is not "loading", a
-- read that never came back is not "no matching transactions", rows that answer a question the
-- admin has since changed are not an answer to the new one, and a question this side has not
-- been able to ask yet is none of those things either.
function Page:txListStatus()
    if self.txBlockedBy ~= nil then return "blocked" end
    if self.txListTimeout == true then return "timeout" end
    if self.txListError ~= nil then return "error" end
    local snap = self.transactions
    if snap == nil then return "loading" end
    if self:txStale() then return "stale" end
    if #(type(snap.entries) == "table" and snap.entries or {}) == 0 then return "empty" end
    return "ready"
end

-- Every state says what it is and what to do next, so "busy" or an unknown code never leaves the
-- admin guessing. This is the read flow only: an adjustment's own refusal keeps its own wording.
function Page:txStatusText(state)
    if state == "loading" then return tr("Admin_Loading") end
    if state == "timeout" then return tr("Admin_Tx_TimedOut") end
    if state == "blocked" then
        local why = self.txBlockedBy
        if why == "names_loading" then return tr("Admin_Tx_NamesLoading") end
        if why == "item_query_too_broad" then return tr("Admin_Tx_ItemTooBroad") end
        if why == "query_too_long" then return tr("Admin_Tx_QueryTooLong") end
        return getText(T .. "Admin_Tx_ItemUnavailable", errorText(why))
    end
    if state == "error" then
        local code = self.txListError
        -- a range this side refused: the boxes are what is wrong, not the server
        if code == "invalid_range" then return tr("Admin_Tx_InvalidRange") end
        if code == "read_failed" then return getText(T .. "Admin_Tx_ListError", tr("Admin_Tx_ReadFailed")) end
        if code == "busy" or code == "server_busy" or code == "rate_limited" then
            return getText(T .. "Admin_Tx_ListError", tr("Admin_Tx_BusyHint"))
        end
        return getText(T .. "Admin_Tx_ListError", errorText(code))
    end
    if state == "stale" then return tr("Admin_Tx_Stale") end
    return tr("Admin_Tx_Empty")
end

function Page:txDetailStatus()
    if self.txDetail ~= nil then return "ready" end
    if self.txDetailTimeout == true then return "timeout" end
    if self.txDetailError ~= nil then return "error" end
    if self.isPending("admin.transaction") or self.txDetailRetry ~= nil then return "loading" end
    if self.txDetailAnswered == true then return "missing" end
    return "loading"
end

function Page:txDetailNoteText(state)
    if state == "ready" then return tr("Admin_Tx_DetailHint") end
    if state == "loading" then return tr("Admin_Loading") end
    if state == "timeout" then return tr("Admin_Tx_DetailTimedOut") end
    if state == "error" then
        local code = self.txDetailError
        if code == "read_failed" then return getText(T .. "Admin_Tx_DetailError", tr("Admin_Tx_ReadFailed")) end
        if code == "busy" or code == "server_busy" or code == "rate_limited" then
            return getText(T .. "Admin_Tx_DetailError", tr("Admin_Tx_DetailBusy"))
        end
        return getText(T .. "Admin_Tx_DetailError", errorText(code))
    end
    return tr("Admin_Tx_NotFound")
end

-- What the read is doing, in two places. The status band over the rows says it in at most two
-- lines (the state, the 200-row cut, an incomplete name index); the help window holds all of it
-- -- every MOD the index could not read, named, so the list is never cut and Ctrl+C copies it
-- whole -- followed by the standing notes. Wrapping happens here, on a layout or when a reply
-- changes what the band says, never per frame (the file's painting rule). A band that needs a
-- different number of lines than the card reserved asks for one layout.
function Page:rebuildTxNotes()
    local snap = self.transactions
    local state = self:txListStatus()
    local parts = {}
    -- a finished read with no rows is the empty state over the list (render), not a band line
    self.txEmpty = state == "empty"
    if state ~= "ready" and state ~= "empty" then parts[#parts + 1] = self:txStatusText(state) end
    local warn = state ~= "ready" and state ~= "loading" and state ~= "empty"
    -- the totals row says the 200-row cut itself ("N matching, the list shows the newest 200");
    -- a reply without totals (an older server) keeps the warning
    if snap ~= nil and snap.truncated == true and type(snap.summary) ~= "table" then
        parts[#parts + 1] = tr("Admin_Tx_Truncated")
        warn = true
    end
    -- the keyword this snapshot was read with was resolved against an index that could not read
    -- every MOD: the warning says what an empty result does not prove. The band only points at the
    -- help card; the card says it in full, over the list of those MODs.
    local gaps = self.txSnapGaps
    local help = {}
    local statusLines = {}
    for _, part in ipairs(parts) do
        help[#help + 1] = part
        statusLines[#statusLines + 1] = { text = part }
    end
    if gaps ~= nil then
        parts[#parts + 1] = tr("Admin_Tx_NamesIncompleteBand")
        warn = true
        local full = tr("Admin_Tx_NamesIncomplete")
        help[#help + 1] = full
        statusLines[#statusLines + 1] = { text = full }
        for _, gap in ipairs(gaps) do
            help[#help + 1] = gap.modId .. ": " .. errorText(gap.reason)
            statusLines[#statusLines + 1] = { text = gap.modId, note = errorText(gap.reason) }
        end
    end
    if #help > 0 then help[#help + 1] = "" end
    local notes = { tr("Admin_Tx_Note"), tr("TxCard_HelpAmount"), tr("Admin_Tx_RangeHint"), tr("Admin_Tx_MoreHelp") }
    local noteLines = {}
    for _, line in ipairs(notes) do
        help[#help + 1] = line
        noteLines[#noteLines + 1] = { text = line }
    end
    self.txNotesText = table.concat(help, "\n")
    local sections = {}
    if #statusLines > 0 then sections[1] = { title = tr("TxCard_HelpStatus"), lines = statusLines } end
    sections[#sections + 1] = { title = tr("TxCard_HelpRead"), lines = noteLines }
    self.txNotesCard = { source = tr("Admin_Tx_Title"), sourceIcon = "transactions", sections = sections }
    local g = self.g
    local width = g and g.txStatusW or self.width
    local lines = {}
    -- two lines at most; a band that has more to say ends in "..." (the help card has it all)
    for _, part in ipairs(parts) do
        for _, line in ipairs(U.wrapText(part, width)) do lines[#lines + 1] = line end
    end
    if #lines > 2 then
        lines[2] = fitText(lines[2] .. " " .. lines[3], width)
        for i = #lines, 3, -1 do lines[i] = nil end
    end
    self.txStatusLines = lines
    self.txStatusToken = warn and "warn" or "textMuted"
    Detail.update(self, "tx:help", tr("Admin_Tx_Title"), self.txNotesText, self.txNotesCard)
    if g ~= nil and self.txInLayout ~= true and #lines ~= (g.txStatusN or 0) then self:layout() end
end

-- The picked transaction, spelled out from the row the server already sent: the whole amount of
-- every currency, every account by name and raw key, the item and its lot, the origin and the
-- posting count -- never fitted to a width, never rounded, never a 0 standing in for something
-- the event did not carry. The reason *text* and the postings themselves are what the record
-- read carries, so this block never claims to be the whole record. nil when the conditions on
-- screen do not return that row at all (a jump straight to an id).
function Page:txSummaryText(e)
    if type(e) ~= "table" then return nil end
    local out = { tr("Admin_Tx_PreviewHint") }
    local function pair(label, value)
        out[#out + 1] = getText(T .. "Admin_Tx_Pair", label, value)
    end
    pair(tr("Admin_Tx_Field_Id"), tostring(e.txId or "-"))
    pair(tr("Wallet_Col_Time"), stampText(e.ts, self.offsetMin))
    local kind = tostring(e.kind or "?")
    pair(tr("Admin_Tx_Field_Kind"), U.kindText(kind)
        .. "  /  " .. txGroupText(e.group))
    pair(tr("Admin_Tx_Amount"), txAmountText(e.amounts))
    pair(tr("Admin_Tx_Account"), txAccountsText(e.accounts))
    if type(e.item) == "string" and e.item ~= "" then
        local label = getText(T .. "Paren", C.wantedName(e.item, e.kinds), e.item)
        local qty = tonumber(e.qty)
        if qty ~= nil and qty > 1 then
            label = label .. "  " .. getText(T .. "Market_Lot", tostring(math.floor(qty)))
        end
        pair(tr("Admin_Tx_Field_Item"), label)
    elseif type(e.sku) == "string" and e.sku ~= "" then
        pair(tr("Admin_Tx_Field_Sku"), e.sku)
    end
    if type(e.category) == "string" and e.category ~= "" then
        pair(tr("Admin_Tx_Field_Category"), U.categoryText(e.category))
    end
    pair(tr("Admin_Tx_Field_Origin"), txSourceName(e))
    if type(e.reasonCode) == "string" and e.reasonCode ~= "" then
        pair(tr("Admin_Tx_Field_Reason"), reasonText(e.reasonCode) or "-")
    end
    -- a count the row did not carry is a dash: "0 postings" would describe a transaction that
    -- moved nothing, which is not what an absent field says
    local postings = tonumber(e.postingCount)
    pair(tr("Admin_Tx_Field_Postings"), postings ~= nil and tostring(math.floor(postings)) or "-")
    if e.rolledBack == true then out[#out + 1] = tr("Wallet_RolledBack") end
    return table.concat(out, "\n")
end

-- Every field of one committed transaction as plain lines, and nothing left out: the origin, the
-- request id, every reference id, every account by its raw key, the whole reason and every
-- posting with both balance chains. The window wraps this for the width it has; the value
-- returned here is the one CopyAll hands over, so a copied record keeps its own line breaks.
function Page:txRecordText(d)
    if type(d) ~= "table" then return nil end
    local out = {}
    local function pair(label, value)
        out[#out + 1] = getText(T .. "Admin_Tx_Pair", label, value)
    end
    pair(tr("Admin_Tx_Field_Id"), tostring(d.txId or "-"))
    pair(tr("Wallet_Col_Time"), stampText(d.ts, self.offsetMin))
    local kind = tostring(d.kind or "?")
    pair(tr("Admin_Tx_Field_Kind"), U.kindText(kind))
    pair(tr("Admin_Tx_Field_Group"), txGroupText(d.group))
    if d.rolledBack == true then out[#out + 1] = tr("Wallet_RolledBack") end
    pair(tr("Admin_Tx_Amount"), txAmountText(d.amounts))
    -- what the fee or the tax came to: the kind's SYSTEM_BURN posting, named on its own line so
    -- it is not left for the reader to find among the postings below
    local feeKey = U.FEE_KEY[kind]
    if feeKey then
        local fee, cur = 0, nil
        for _, p in ipairs(type(d.postings) == "table" and d.postings or {}) do
            local amount = type(p) == "table" and EC.accountClass(p.account) == "burn" and tonumber(p.amount) or nil
            if amount then fee, cur = fee + amount, p.currency end
        end
        if cur then pair(tr(feeKey), amountText(fee) .. " " .. currencyName(cur)) end
    end
    pair(tr("Admin_Tx_Field_Origin"), txSourceName(d))
    if type(d.actor) == "string" and d.actor ~= "" then pair(tr("Admin_Tx_Field_Actor"), U.actorText(d.actor)) end
    if d.kind ~= "exchange_deposit" and type(d.sourceMod) == "string" and d.sourceMod ~= "" then
        pair(tr("Admin_Tx_Field_Mod"), d.sourceMod)
    end
    -- its own line: a request id has no space in it, so it is the one field word wrap cannot
    -- break and the one that must never share a line with anything else
    pair(tr("Admin_Tx_Field_Request"), tostring(d.requestId or "-"))
    if type(d.epoch) == "string" or d.seq ~= nil then
        pair(tr("Admin_Tx_Field_Event"), tostring(d.epoch or "-") .. ":" .. tostring(d.seq or "-"))
    end
    local ref = d.ref
    if type(ref) == "table" and (ref.id ~= nil or ref.type ~= nil) then
        local id = tostring(ref.id or "-")
        pair(tr("Admin_Tx_Field_Ref"), getTextOrNull(T .. "Admin_Tx_RefType_" .. tostring(ref.type), id)
            or getText(T .. "Admin_Tx_Pair", U.unknownText("tx ref type", ref.type), id))
    end
    for _, key in ipairs(TX_REF_KEYS) do
        if d[key] ~= nil then out[#out + 1] = getText(T .. "Admin_Tx_Ref_" .. key, tostring(d[key])) end
    end
    if type(d.item) == "string" and d.item ~= "" then
        local label = getText(T .. "Paren", itemName(d.item), d.item)
        local qty = math.floor(tonumber(d.qty) or 0)
        if qty > 1 then label = label .. "  " .. getText(T .. "Market_Lot", tostring(qty)) end
        pair(tr("Admin_Tx_Field_Item"), label)
    end
    if type(d.sku) == "string" and d.sku ~= "" then pair(tr("Admin_Tx_Field_Sku"), d.sku) end
    -- the SKU's catalog category, where the event carried one: a shop movement is reconciled
    -- against the catalog row it came from, and the category is part of that row now
    if type(d.category) == "string" and d.category ~= "" then
        pair(tr("Admin_Tx_Field_Category"), U.categoryText(d.category))
    end
    -- every account the transaction touched, one per line
    for _, account in ipairs(type(d.accounts) == "table" and d.accounts or {}) do
        pair(tr("Admin_Tx_Account"), accountName(account))
    end
    pair(tr("Admin_Tx_Field_Reason"), reasonText(d.reasonCode, d.reasonText) or "-")
    local postings = type(d.postings) == "table" and d.postings or {}
    pair(tr("Admin_Tx_Field_Postings"), tostring(#postings))
    for i, p in ipairs(postings) do
        if type(p) == "table" then
            out[#out + 1] = ""
            txPostingLines(out, i, p)
        end
    end
    return table.concat(out, "\n")
end

-- ----- enabling -----

-- The list and the detail view are both reads, so a read-only role drives the whole page. Only
-- the modal flag and the two money commands can take a control away.
function Page:updateEnabled()
    local read = self.owner:readAllowed()
    local modal = self.owner.dialog ~= nil
    local txRead = read and not modal
    setEntryEditable(self.txEntry, txRead)
    self.txF:setEnabled(txRead)
    self.txReadOn = txRead
    self:updateTxPager()
    for _, b in ipairs(self.txCurButtons) do b:setEnable(txRead) end
    for _, b in ipairs(self.txModeButtons) do b:setEnable(txRead) end
    self.txClearButton:setEnable(txRead)
    self.txFilterButton:setEnable(txRead)
    self.txMoreButton:setEnable(txRead)
    self.txRetryButton:setEnable(txRead and not self.isPending("admin.transactions"))
    self.txAccountClearButton:setEnable(txRead and self.txAccount ~= nil)
    self.txItemButton:setEnable(txRead)
    self.txItemClearButton:setEnable(txRead and self.txItem ~= nil)
    -- a dialog owns the panel: the box greys out and the candidate list must not hang over it
    self.txAccountPicker:setEditable(txRead)
end

-- ----- the filter sheet's viewport -----

-- A short window folds the conditions into a sheet, and a sheet is a form: the exit row is pinned
-- to the bottom of the page and the conditions above it are one scrolling column. The offset is
-- the page's own -- every control is placed explicitly by layout(), so the engine's scroll is
-- never used -- and it answers both the keyboard's scroll contract (MinidoracatUI/Focus.lua scrollBy) and the
-- native ISScrollBar, which speaks in negative offsets. The same contract the shop editor's
-- field area answers.
function Page:maxScrollOffset()
    return math.max(0, (self.sheetContentH or 0) - (self.sheetViewH or 0))
end

function Page:getScrollHeight() return self.sheetContentH or 0 end
function Page:getScrollAreaHeight() return self.sheetViewH or 0 end
function Page:getYScroll() return -(self.scrollOffset or 0) end
function Page:setYScroll(value) self:setScrollOffset(-value) end

function Page:setScrollOffset(offset)
    local clamped = math.max(0, math.min(offset, self:maxScrollOffset()))
    if clamped == (self.scrollOffset or 0) then return end
    self.scrollOffset = clamped
    self:layout()
    -- the rows that came on and off the sheet came on and off the keyboard's list with them
    if C.Keyboard and C.Keyboard.invalidate then pcall(C.Keyboard.invalidate, self.owner.owner) end
end

function Page:onMouseWheel(del)
    if self:maxScrollOffset() <= 0 then return false end
    self:setScrollOffset((self.scrollOffset or 0) + del * lineH() * 3)
    return true
end

-- ----- geometry -----

-- Every row below places exactly one band of conditions at the y it is given and answers with the
-- height it took, so the card and the sheet are the same rows in two orders and neither invents a
-- geometry of its own. `visible` is the page's answer for that row alone: on the sheet a row that
-- does not fit the viewport whole is off the sheet, and a row that is off it keeps neither the
-- engine's text focus nor a popup.

-- The everyday row: the keyword, then the shared filter row (UI.FilterBar) -- the source (a
-- fixed enumeration fed once in createChildren, so a search that matched nothing still offers
-- every other source), the days, the sort and the page chips. A rev-12 bar flows on beside the
-- keyword (its custom days open as a band of their own under it); a rev-11 bar keeps its chips
-- and starts under the keyword. `w` is the row's own width (the sheet keeps a gutter for its
-- scrollbar); returns the height. A hidden row blurs its day boxes and closes its calendar and
-- dropdown -- so a measuring pass passes the visibility the row has (FilterBar:layout(false)
-- blurs).
function Page:layoutTxMain(visible, y, w)
    local g = self.g
    local f = self.txF
    local eh = entryH()
    g.txSearchLabelY = y + math.floor((eh - fontH.small) / 2)
    local x = PAD + textWidth(tr("Admin_Tx_SearchLabel")) + 6
    if not visible and self.txEntry:isFocused() then self.txEntry:unfocus() end
    self.txEntry:setVisible(visible)
    self.txEntry:setX(x); self.txEntry:setY(y)
    -- room for the whole placeholder (clear button included), up to 40% of the row
    local searchW = math.max(math.min(240, math.floor(w * 0.3)), textWidth(tr("Admin_Tx_Search")) + 36)
    self.txEntry:setWidth(math.min(searchW, math.floor(w * 0.4))); self.txEntry:setHeight(eh)
    local right = PAD + w
    if self.txOneRow then
        local bx = x + self.txEntry.width + PAD
        local bottom = f:layout(bx, y + math.floor((eh - f.height) / 2), math.max(bx + 60, right), visible)
        return math.max(eh, bottom - y)
    end
    return f:layout(PAD, y + eh + 4, right, visible) - y
end

-- The advanced conditions, under the action row while they are open: the exact account and the
-- exact item on one row, then the currency, the keyword's match mode and the account class,
-- wrapped onto as many rows as the width forces. `w` is the page's width (less the sheet's
-- gutter); returns the height.
function Page:layoutTxAdvanced(visible, y, w, eh)
    local critH = self:layoutTxCriteria(visible, y, w, eh)
    return critH + 4 + self:layoutTxOptions(visible, y + critH + 4, w, eh)
end

-- Each segment is a muted label and its controls, kept whole: one that does not fit what is
-- left of the row starts the next one. Chips keep their whole label (a segment that does not
-- fit wraps instead); only a chip wider than the whole row is cut, and reads whole in its tooltip.
function Page:layoutTxOptions(visible, y, w, eh)
    local g = self.g
    local ch = chipH()
    local right = w - PAD
    local cap = math.max(24, right - PAD)
    local x, rowY = PAD, y
    local function segment(labelKey, width)
        local labelW = textWidth(tr(labelKey)) + 6
        if x > PAD and x + labelW + width > right then x, rowY = PAD, rowY + eh + 4 end
        local at = x
        x = x + labelW + width + PAD
        return at, at + labelW, rowY + math.floor((eh - fontH.small) / 2)
    end
    local function chips(buttons, labelKey)
        local width = 0
        for i, b in ipairs(buttons) do
            width = width + math.min(textWidth(b.fullTitle) + 20, cap) + (i > 1 and 4 or 0)
        end
        local labelX, cx, labelY = segment(labelKey, width)
        for _, b in ipairs(buttons) do
            b:setVisible(visible)
            b:setWidth(math.min(textWidth(b.fullTitle) + 20, cap)); b:setHeight(ch)
            b:setX(cx); b:setY(rowY + math.floor((eh - ch) / 2))
            U.setButtonTitle(b, b.fullTitle)
            cx = cx + b.width + 4
        end
        return labelX, labelY
    end
    g.txCurLabelX, g.txCurTextY = chips(self.txCurButtons, "Admin_Tx_Currency")
    g.txModeLabelX, g.txModeTextY = chips(self.txModeButtons, "Admin_Tx_Match")
    local combo = self.txAccountCombo
    local fh = self.txF.height
    combo:setWidth(math.min(self.txAccountW or combo.width, math.max(110, w - PAD * 2)))
    combo:setHeight(fh)
    combo.baseHeight = fh
    local comboX
    g.txClassLabelX, comboX, g.txClassTextY = segment("Admin_Tx_AccountClass", combo.width)
    combo:setX(comboX); combo:setY(rowY + math.floor((eh - fh) / 2))
    if not visible then closeCombo(combo) end
    combo:setVisible(visible)
    return rowY + eh - y
end

-- The exact-account row: the shared player picker's box (its candidate list drops over whatever
-- is under it) with its clear chip, then the item picker's button with its own. Both conditions
-- read as what they are -- the account and the item currently locked -- and neither is ever
-- changed by the keyword next to them. `w` is the width the row shares out: the page's own,
-- less the sheet's scrollbar gutter while that is what the row sits in. Every chip keeps its
-- whole label: when the item group does not fit beside the account group it starts a second
-- row instead of cutting "Clear account" to "Clear ac...". Returns the height it took.
function Page:layoutTxCriteria(visible, y, w, eh)
    local g = self.g
    local ch = chipH()
    local avail = w - PAD * 2
    local accountLabelW = textWidth(tr("Admin_Tx_AccountExact")) + 6
    local itemLabelW = textWidth(tr("Admin_Tx_Item")) + 6
    local budget = math.max(120, avail - accountLabelW - itemLabelW - 12 - PAD)
    local pickW = math.max(60, math.floor(budget * 0.34))
    local clearW = textWidth(self.txAccountClearButton.fullTitle) + 20
    local itemClearW = textWidth(self.txItemClearButton.fullTitle) + 20
    -- the button says which item is locked, so the condition is readable without opening it
    local label = self.txItem ~= nil and getText(T .. "Admin_Tx_ItemPicked", itemName(self.txItem))
        or tr("Admin_Pick_Title")
    local itemNat = textWidth(label) + 20
    local accountW = accountLabelW + pickW + 6 + clearW
    local wrap = accountW + PAD + itemLabelW + itemNat + 6 + itemClearW > avail
    -- a picked item's name is the one label that may still be longer than a whole row
    local itemW = math.max(48, math.min(itemNat, avail - itemLabelW - 6 - itemClearW))
    local itemY = wrap and (y + eh + 4) or y
    g.txAccountLabelY = y + math.floor((eh - fontH.small) / 2)
    g.txItemLabelY = itemY + math.floor((eh - fontH.small) / 2)
    local x = PAD + accountLabelW
    self.txAccountPicker:setVisible(visible)
    -- the candidate list may use everything under the box; the page is the only clip
    self.txAccountPicker:layout(x, y, pickW, math.max(eh, self.height - y - PAD))
    x = x + pickW + 6
    self.txAccountClearButton:setVisible(visible)
    self.txAccountClearButton:setX(x); self.txAccountClearButton:setY(y + math.floor((eh - ch) / 2))
    self.txAccountClearButton:setWidth(clearW); self.txAccountClearButton:setHeight(ch)
    U.setButtonTitle(self.txAccountClearButton, self.txAccountClearButton.fullTitle)
    x = wrap and PAD or (x + clearW + PAD)
    local chipY = itemY + math.floor((eh - ch) / 2)
    g.txItemLabelX = x
    x = x + itemLabelW
    self.txItemButton.fullTitle = label
    self.txItemButton:setVisible(visible)
    self.txItemButton:setX(x); self.txItemButton:setY(chipY)
    self.txItemButton:setWidth(itemW); self.txItemButton:setHeight(ch)
    U.setButtonTitle(self.txItemButton, label)
    x = x + itemW + 6
    self.txItemClearButton:setVisible(visible)
    self.txItemClearButton:setX(x); self.txItemClearButton:setY(chipY)
    self.txItemClearButton:setWidth(itemClearW); self.txItemClearButton:setHeight(ch)
    U.setButtonTitle(self.txItemClearButton, self.txItemClearButton.fullTitle)
    -- what is actually locked, on the right of the item group: a picked account is a fact about
    -- the read, not a hint in a box the admin may have typed over since. It is dropped only when
    -- the card has no room for it at all -- the summary band and the rows still name the
    -- account, so nothing is lost by not painting a two-letter stub here.
    local restW = w - PAD - (x + itemClearW + PAD)
    g.txLockedX = x + itemClearW + PAD
    g.txLockedText = (self.txAccount ~= nil and restW >= 40)
        and fitText(getText(T .. "Admin_Tx_AccountPicked", self.txAccount), restW)
        or nil
    return itemY + eh - y
end

-- The totals row over the list: what the server summed over *every* matching, not rolled-back
-- transaction (not just the 200 listed) -- the match count, money into and out of the players'
-- side and money traded between players (per currency: the one the read was narrowed to, else
-- each it carried), then the share of each source. Each part is a label and its figure kept
-- whole; a part that does not fit what is left of the line starts the next one. Laid out into
-- draw ops here (data or width changes only) so the frame only paints. Returns the height; 0 for
-- a reply without totals (an older server) or with no match.
function Page:layoutTxSummary(width)
    self.txSumOps = nil
    local snap = self.transactions
    local s = snap and snap.summary
    local count = type(s) == "table" and tonumber(s.n) or nil
    if count == nil or count <= 0 then return 0 end
    local sep = tr("TxCard_Sep")
    local icon = math.min(16, fontH.small)
    local segs = {}
    local function part(seg, k, str, token, w)
        seg[#seg + 1] = { k = k, s = str, token = token, w = w or textWidth(str) }
    end
    local seg = {}
    part(seg, "text", getText(T .. "TxCard_SumMatched", amountText(count)), "text")
    if snap.truncated == true then
        part(seg, "text", getText(T .. "TxCard_SumCapped", tostring(#(type(snap.entries) == "table" and snap.entries or {}))), "textMuted")
    end
    segs[1] = seg
    local byCur = type(s.byCurrency) == "table" and s.byCurrency or {}
    local curs = {}
    if self.txSnapCur ~= nil then
        curs[1] = self.txSnapCur
    else
        for _, id in ipairs(EC.CURRENCY_ORDER) do
            if type(byCur[id]) == "table" then curs[#curs + 1] = id end
        end
    end
    for _, id in ipairs(curs) do
        local f = type(byCur[id]) == "table" and byCur[id] or {}
        local i, o, t = tonumber(f.i) or 0, tonumber(f.o) or 0, tonumber(f.t) or 0
        if self.txSnapCur ~= nil or i ~= 0 or o ~= 0 or t ~= 0 then
            seg = {}
            part(seg, "coin", id, nil, icon)
            part(seg, "text", tr("TxCard_SumIn"), "textMuted")
            part(seg, "text", "+" .. amountText(i), "positive")
            segs[#segs + 1] = seg
            seg = {}
            part(seg, "text", tr("TxCard_SumOut"), "textMuted")
            part(seg, "text", "-" .. amountText(o), "negative")
            segs[#segs + 1] = seg
            seg = {}
            part(seg, "text", tr("TxCard_SumBetween"), "textMuted")
            part(seg, "icon", "transactions", "text", icon)
            part(seg, "text", amountText(t), "text")
            segs[#segs + 1] = seg
        end
    end
    -- the share of each source by count: the three largest, the rest as one "other"
    local groups, total = {}, 0
    for group, n in pairs(type(s.byGroup) == "table" and s.byGroup or {}) do
        n = tonumber(n) or 0
        if n > 0 then
            groups[#groups + 1] = { g = tostring(group), n = n }
            total = total + n
        end
    end
    if #groups > 1 then
        EC.sortSafe(groups, function(a, b)
            if a.n ~= b.n then return a.n > b.n end
            return a.g < b.g
        end)
        local shown = #groups > 4 and 3 or #groups
        local list, rest = nil, total
        for k = 1, shown do
            local pct = getText(T .. "TxCard_GroupShare", txGroupText(groups[k].g), tostring(math.floor(groups[k].n * 100 / total + 0.5)))
            list = list and (list .. sep .. pct) or pct
            rest = rest - groups[k].n
        end
        if rest > 0 then
            list = list .. sep .. getText(T .. "TxCard_GroupShare", txGroupText("other"), tostring(math.floor(rest * 100 / total + 0.5)))
        end
        seg = {}
        part(seg, "text", fitText(getText(T .. "TxCard_BySource", list), width), "textMuted")
        segs[#segs + 1] = seg
    end
    local lh = lineH()
    local ops = {}
    local x, y = 0, 0
    for _, sg in ipairs(segs) do
        local segW = 0
        for k, p in ipairs(sg) do segW = segW + p.w + (k > 1 and 4 or 0) end
        if x > 0 and x + segW > width then x, y = 0, y + lh end
        for k, p in ipairs(sg) do
            if k > 1 then x = x + 4 end
            p.x = PAD + x
            -- text sits on the line; an icon is centred on the text's height
            p.y = p.k == "text" and y or (y + math.floor((fontH.small - icon) / 2))
            ops[#ops + 1] = p
            x = x + p.w
        end
        x = x + 16
    end
    self.txSumOps = ops
    return y + lh + 4
end

-- The card: the everyday row, the action row (more filters, clear, retry, help), the advanced
-- conditions while they are open, the status band, then the rows. Short windows fold the
-- conditions into a filter sheet; results and complete information keep real viewports.
function Page:layout()
    local w, h = self.width, self.height
    local lh, eh = lineH(), entryH()
    local pageH = chipH()
    local lstW = math.max(160, w - PAD * 2)
    local g = {}
    self.g = g
    self.txInLayout = true
    -- the window owns the zone; the calendar popup reads it off whichever panel attached the box
    self.offsetMin = self.owner.offsetMin
    local on = self:getIsVisible()
    local txTop, txBottom = CARD_TITLE_H + 4, h
    local adv = self.txAdvOpen == true
    self:updateTxMore()
    -- the status band is wrapped first: the rows start under exactly the lines it needs
    g.txStatusW = lstW
    self:rebuildTxNotes()
    g.txStatusN = #self.txStatusLines
    local statusH = g.txStatusN > 0 and (g.txStatusN * lh + 4) or 0
    -- the totals row sits right under the status band, wrapped to the same width
    g.txSumOff = statusH
    statusH = statusH + self:layoutTxSummary(lstW)
    -- the first pass only decides whether the card is a compact one; it passes the visibility
    -- the rows have now, so measuring never blurs a day box the admin is typing in
    local condH = self:layoutTxMain(on, txTop, lstW) + 4 + pageH + 4
    if adv then condH = condH + self:layoutTxAdvanced(on, txTop, w, eh) + 4 end
    self.txCompact = txBottom - lh - txTop - condH - statusH - 8 < listRowH() * 2
    local filterSheet = self.txCompact and self.txFiltersOpen == true
    local results = on and not filterSheet
    local showFilters = on and (not self.txCompact or filterSheet)
    self.txFilterButton.fullTitle = tr(filterSheet and "Admin_Tx_Results" or "Admin_Tx_Filters")
    local actionY, pagerSpace, statusY = txTop, 0, nil
    if filterSheet then
        -- The exit row is pinned to the bottom of the page: the way out of the sheet (and Clear
        -- and Retry with it) is a real button at every size, never something the conditions above
        -- it pushed past the page's edge. What is left is the viewport, and the conditions scroll
        -- inside it -- clamping them under the pinned row would only hide the last ones.
        actionY = h - PAD - pageH
        local top = 4
        local viewH = math.max(pageH, actionY - 6 - top)
        local rowW = math.max(60, lstW - SHEET_GUTTER)
        local sheetW = math.max(120, w - SHEET_GUTTER)
        -- measured at the sheet's own width, which is the width it is placed at below
        local mainH = self:layoutTxMain(showFilters, top, rowW)
        local critH = adv and self:layoutTxCriteria(showFilters, top, sheetW, eh) or 0
        local optH = adv and self:layoutTxOptions(showFilters, top, sheetW, eh) or 0
        local contentH = mainH + (adv and (critH + 4 + optH + 4) or 0)
        self.sheetContentH, self.sheetViewH = contentH, viewH
        local maxOffset = math.max(0, contentH - viewH)
        local offset = math.max(0, math.min(self.scrollOffset or 0, maxOffset))
        self.scrollOffset = offset
        local bottom = top + viewH
        local y = top - offset
        self:layoutTxMain(showFilters and y >= top and y + mainH <= bottom, y, rowW)
        y = y + mainH + 4
        self:layoutTxCriteria(adv and showFilters and y >= top and y + critH <= bottom, y, sheetW, eh)
        y = y + critH + 4
        self:layoutTxOptions(adv and showFilters and y >= top and y + optH <= bottom, y, sheetW, eh)
        local bar = self.txSheetBar
        bar:setVisible(showFilters and maxOffset > 0)
        bar:setX(w - PAD - 17); bar:setY(top)
        bar:setWidth(17); bar:setHeight(viewH)
    else
        local mainH = self:layoutTxMain(showFilters, txTop, lstW)
        self.sheetContentH, self.sheetViewH = 0, 0
        self.txSheetBar:setVisible(false)
        if showFilters then actionY = txTop + mainH + 4 end
        pagerSpace = self.txCompact and (pageH * 2 + 12) or 0
        statusY = actionY + pageH + 4
        local advShown = adv and showFilters
        local advH = self:layoutTxAdvanced(advShown, statusY, w, eh)
        if advShown then statusY = statusY + advH + 4 end
    end
    -- the compact card offers no advanced conditions (the sheet holds them); the full card needs
    -- no sheet button
    txButtonRow(self.txActionButtons, on, PAD, actionY, lstW - pagerSpace, pageH,
        not self.txCompact and self.txFilterButton or nil,
        (self.txCompact and not filterSheet) and self.txMoreButton or nil)
    -- the compact card hides the filter row, so its own two page chips sit on the action row
    local compactPager = on and self.txCompact and not filterSheet
    for i, button in ipairs({ self.txPrevButton, self.txNextButton }) do
        button:setVisible(compactPager)
        if compactPager then
            button:setX(w - PAD - (3 - i) * (pageH + 4))
            button:setY(actionY); button:setWidth(pageH); button:setHeight(pageH)
            U.setButtonTitle(button, button.fullTitle)
        end
    end
    statusY = statusY or (actionY + pageH + 4)
    g.txStatusY = statusY
    g.txSumY = statusY + g.txSumOff
    g.txSelectY = txBottom - lh
    -- the rows get the whole workspace under the band: the record they describe is a window of
    -- its own, so nothing here has to be traded for it
    local txListY = statusY + statusH
    local listH = g.txSelectY - 4 - txListY
    U.placeList(self.txList, results, PAD, txListY, lstW, math.max(1, listH))

    self.itemPicker:setX(0); self.itemPicker:setY(0)
    self.itemPicker:resize(w, h)

    self:rebuildTransactions()
    self:updateEnabled()
    self.txInLayout = false
end

-- The controller sizes the page on every one of its own layouts: the labels and the rows are
-- data driven, so they are rebuilt even when the box did not move.
function Page:resize(width, height)
    if self.width ~= width then self:setWidth(width) end
    if self.height ~= height then self:setHeight(height) end
    self:layout()
end

-- Hiding the page is what takes its controls off the keyboard's list and off the screen, so the
-- children follow the flag. Snapshots are kept: coming back to the page must not re-read what is
-- already known (the poll and the retry chip are what re-read).
function Page:setVisible(visible)
    local was = self:getIsVisible()
    local offsetChanged = visible and self.offsetMin ~= self.owner.offsetMin
    ISPanel.setVisible(self, visible)
    if visible then
        self.offsetMin = self.owner.offsetMin
        -- the item-name index is loaded on demand and only ever once: this is the page that
        -- needs it, so this is where it starts
        if self.txQuery ~= nil then self.txNamesDirty = true end
        -- a record a jump asked for while this page was still off screen
        if self.txDetailOpenPending == true then self:showTxDetail(true) end
    else
        closeCombo(self.txAccountCombo)
        self.txF:blur()   -- the day boxes and their calendar
        self.txAccountPicker:close()
        self.itemPicker:close()
        pcall(function() self.txEntry:unfocus() end)
        self.txDetailOpenPending = nil
        Detail.close(self)
    end
    if self.txList ~= nil and (was ~= visible or offsetChanged) then self:layout() end
end

-- ----- drawing -----

-- One view: the list of committed transactions. It is a read, so nothing it draws is ever armed
-- by write permission, and one transaction's record is painted by the detail window, not here.
function Page:prerender()
    if self.txSheetBar:getIsVisible() then self.txSheetBar:updatePos() end
    -- a deposit source was taken or renamed (config push): the rows, and an open record's card and
    -- its copyable text, follow. Tracked apart: a layout may have rebuilt the rows already.
    if self.txSources ~= C.exchangeSources then self:rebuildTransactions() end
    if self.txDetailSources ~= C.exchangeSources then
        self.txDetailSources = C.exchangeSources
        if self.txDetailTx ~= nil then
            self.txDetailSummary = self:txSummaryText(self.txDetailEntry)
            if self.txDetail ~= nil then self.txDetailText = self:txRecordText(self.txDetail) end
            self:showTxDetail(false)
        end
    end
    self:drawTxList()
end

-- A finished read with no rows says so over the empty list, after the list has painted its own
-- background. The next step is the action row's "clear filters"; the slot's measurement is
-- cached per body and width, so this allocates nothing per frame.
function Page:render()
    local list = self.txList
    if self.txEmpty ~= true or not list:getIsVisible() then return end
    U.emptyState(self, "tx", list.x, list.y, list.width, list.height, tr("Admin_Tx_Empty"),
        tr("Admin_Tx_EmptyBody"))
    U.drawEmptyState(self, "tx")
end

-- The labels of every condition row on screen and the status band over the rows, wrapped by
-- rebuildTxNotes so the card could reserve exactly the lines it needs (the whole text is in the
-- help window). Seven states are told apart, so a first read that failed never reads as
-- "loading", a timeout never reads as "no matching transactions", a question this side could not
-- ask yet says why, and rows that answer a question the admin has since changed say so instead
-- of pretending to answer the new one.
function Page:drawTxList()
    local g = self.g
    if not (self.txCompact and self.txFiltersOpen) then
        card(self, 0, 0, self.width, self.height, tr("Admin_Tx_Title"))
    end
    local f = self.txF
    -- the shared row's own labels; the bar draws nothing while that row is off the sheet
    f:draw(self)
    if self.txEntry:getIsVisible() then
        text(self, tr("Admin_Tx_SearchLabel"), PAD, g.txSearchLabelY, "textMuted")
    end
    if self.txAccountClearButton:getIsVisible() then
        text(self, tr("Admin_Tx_AccountExact"), PAD, g.txAccountLabelY, "textMuted")
        text(self, tr("Admin_Tx_Item"), g.txItemLabelX, g.txItemLabelY, "textMuted")
        if g.txLockedText then text(self, g.txLockedText, g.txLockedX, g.txItemLabelY, "accent") end
    end
    if self.txCurButtons[1]:getIsVisible() then
        text(self, tr("Admin_Tx_Currency"), g.txCurLabelX, g.txCurTextY, "textMuted")
        text(self, tr("Admin_Tx_Match"), g.txModeLabelX, g.txModeTextY, "textMuted")
        text(self, tr("Admin_Tx_AccountClass"), g.txClassLabelX, g.txClassTextY, "textMuted")
    end
    if self.txList:getIsVisible() then
        local lines, lh = self.txStatusLines, lineH()
        for i = 1, #lines do
            text(self, lines[i], PAD, g.txStatusY + (i - 1) * lh, self.txStatusToken)
        end
        -- the totals row, laid out by layoutTxSummary
        local ops = self.txSumOps
        if ops ~= nil then
            local y0 = g.txSumY
            local Icons = U.framework and U.framework.Icons
            for i = 1, #ops do
                local op = ops[i]
                if op.k == "text" then
                    text(self, op.s, op.x, y0 + op.y, op.token)
                elseif op.k == "coin" then
                    U.drawCoin(self, op.s, op.x, y0 + op.y, op.w)
                elseif Icons ~= nil then
                    Icons.draw(self, op.s, op.x, y0 + op.y, op.w, U.color(op.token), 1)
                end
            end
        end
    end
    if self.txList:getIsVisible() then
        local hint = tr("Admin_Tx_Select")
        if self.txCompact then
            hint = tostring(self.txF.page) .. "/" .. tostring(self.txF.pages or 1) .. "  " .. hint
        end
        text(self, fitText(hint, self.width - PAD * 2), PAD, g.txSelectY, "textMuted")
    end
end

-- ----- lifecycle -----

-- A refresh re-reads the list, and the record on screen with it: a window left open over a
-- transaction must not go stale because the list was refreshed under it. The controller has
-- already checked read permission and the command cooldown guards the rest.
function Page:refresh()
    self:requestTransactions()
    if self.txDetailTx ~= nil and Detail.isOpen(self, "tx:" .. self.txDetailTx) then
        self:requestTxDetail(self.txDetailTx)
    end
end

-- The clock the controller drives while this page is the one on screen and reading is allowed.
-- The list's search box and filter row share it: a typed word (or a typed day) costs one command
-- per pause, a chip costs one on the next frame. The item-name index is stepped by the same
-- clock and asked exactly once per keyword, so the read that needs it waits for it instead of
-- going out under half an index. The sent state is recorded when the request leaves -- never when
-- the answer lands -- so a server that says "busy" is reported once instead of asked again in a
-- loop; the 30 s poll and the retry chip are what retry.
function Page:tick(now)
    -- number compares only while nothing moved: the keyword's item set is resolved when the
    -- keyword or the mode changed, while the index is still loading, and once more when the
    -- index reaches its terminal state (revision bumps exactly once)
    if self.txNamesDirty == true or self.txNamesWait == true
        or (self.txQuery ~= nil and self.txNamesRev ~= nil
            and (tonumber(ItemNames.revision) or 0) ~= self.txNamesRev) then
        self:resolveItemTypes()
    end
    if self.txQueryAt and now - self.txQueryAt > TX_DEBOUNCE_MS then
        self.txQueryAt = nil
        self:requestTransactions()
    elseif not self.txQueryAt and (self.txDirty == true or self.txAsked ~= true) then
        self:requestTransactions()
    end
    -- the record read is its own command: a list read in flight must never starve it
    if self.txDetailRetry ~= nil and not self.isPending("admin.transaction") then
        self:requestTxDetail(self.txDetailRetry)
    end
end

-- The permission collapse: everything this page learned from the server, everything it was
-- waiting for and every condition it was reading with is dropped, and the page reads as one that
-- was never opened. Both pickers are closed and emptied -- a candidate list or a locked account
-- is information about this server too. No command is sent, and nothing is asked for again until
-- the controller says reading is allowed once more.
function Page:clear()
    self.transactions = nil
    self.txEmpty = false
    self:clearTxDetail()
    self.txDetailRequestId = nil
    self.txRequestId = nil
    self.txReqSig, self.txSnapSig = nil, nil
    self.txNamesGaps, self.txReqGaps, self.txSnapGaps = nil, nil, nil
    self.txFromMs, self.txToMs = nil, nil
    self.txSnapCur = nil
    self.txSumOps = nil
    self.txListError = nil
    self.txListTimeout = false
    self.txBlockedBy = nil
    self.txSelectedTx = nil
    self.txSelected = nil
    self.txAccount = nil
    self.txItem = nil
    self.txItemTypes, self.txItemTypesKey = nil, ""
    self.txItemTypesError, self.txNamesWait = nil, false
    self.txNamesDirty = false
    self.txNamesRev = nil
    self.txAccountPicker:setText("")
    self.txAccountPicker:close()
    self.itemPicker:close()
    self.txList:setSelectedIndex(nil)
    self.txAsked = false
    self.txDirty = false
    self.txQueryAt = nil
end

function Page:dispose()
    closeCombo(self.txAccountCombo)
    pcall(function() self.txEntry:unfocus() end)
    self.txF:blur()
    self.txAccountPicker:dispose()
    self.itemPicker:dispose()
    self.transactions = nil
    self:clearTxDetail()
    self.txListError = nil
    self.txListTimeout = false
    self.txBlockedBy = nil
    self.txSelected = nil
    self.txItemTypes = nil
end

-- ---------- module API ----------

-- owner: the admin controller. Returns an initialised child that the owner adds, positions and
-- resizes. No command is sent, and the three transport functions are the owner's own.
function P.create(owner, send, isPending, newRequestId)
    local o = ISPanel:new(0, 0, 600, 300)
    setmetatable(o, Page)
    o.background = false
    o.owner = owner
    o.send, o.isPending, o.newRequestId = send, isPending, newRequestId
    o.offsetMin = owner.offsetMin
    o.txFiltersOpen = false
    o.scrollOffset = 0
    o.txMatchMode = "contains"
    o.txItemTypesKey = ""
    o.txNamesWait = false
    o.txNamesDirty = false
    o:initialise()
    o:instantiate()   -- builds the children now; the owner only has to addChild/resize
    o:setVisible(false)
    return o
end

return P
