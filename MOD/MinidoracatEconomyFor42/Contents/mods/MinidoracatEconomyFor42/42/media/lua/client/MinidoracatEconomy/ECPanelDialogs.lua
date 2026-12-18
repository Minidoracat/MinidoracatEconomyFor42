-- MinidoracatEconomyFor42 — Economy Center modal dialogs (client). The panels the player pages
-- add over themselves: the shop buy / sell dialog, the one market / auction dialog that carries
-- every step of both trade pages (purchase, cancel, backpack picker, pricing, bid, create), and
-- the wallet's two-step transfer dialog. All are plain child panels of the window: the window
-- owns them, sizes them against the band it gave them (Panel:layoutDialog) and confirms the
-- trades through its own submitBuy / submitSell / submitMarket / submitAuction; the transfer
-- dialog sends its own write and leaves the in-flight marker on the window (transferPending), so
-- an answer that lands after it closed is still toasted. Nothing here reaches for C.Panel.
--
-- Controls, row builders and the reader / summary helpers come from the page toolkit
-- (ECPanelWidgets), the drawing and formatting primitives from ECWidgets — no copies here.

require "ISUI/ISPanel"

if not MinidoracatEconomy or not MinidoracatEconomy.Client or not MinidoracatEconomy.Client.UI then
    require "MinidoracatEconomy/ECWidgets"
end
require "MinidoracatEconomy/ECKeyboard"
require "MinidoracatEconomy/ECPanelWidgets"
require "MinidoracatEconomy/ECPlayerPicker"

local EC = MinidoracatEconomy
local C = EC.Client
local U = C.UI
local W = C.PanelWidgets
local Keys = C.Keyboard

local D = {}
C.PanelDialogs = D

local PAD, CHIP_H, T = U.PAD, U.CHIP_H, U.T
local fontH = U.fontH
local Button = U.Button
local fill, border, text, textWidth, fitText, textRight, textCentre = U.fill, U.border, U.text, U.textWidth, U.fitText, U.textRight, U.textCentre
local amountText = U.amountText
local entryText = U.entryText
local ITEM_ICON = W.ITEM_ICON
local newEntry, detailLine, readerHeight = W.newEntry, W.detailLine, W.readerHeight
local newReader, capacityLines = U.newReader, W.capacityLines
local setSummary, summaryMoved, placeField, drawIcon = W.setSummary, W.summaryMoved, W.placeField, W.drawIcon
local ceilPercent, listingFee = W.ceilPercent, W.listingFee
local tileSize, gridCandidate, CandidateCell = W.tileSize, W.gridCandidate, W.CandidateCell
local currencyIds, currencyLabel, moneyText = W.currencyIds, W.currencyLabel, W.moneyText

-- A cap or a remaining allowance the server did not send is unknown, never zero.
local function amountOrDash(value)
    local n = tonumber(value)
    return n and amountText(n) or getText(T .. "Shop_NoQuote")
end

-- This sku's quote in one currency, out of the row's own quote list (shopRow built it from
-- sku.prices). nil means this currency is simply not offered for it.
local function shopQuote(row, currency)
    for _, q in ipairs((row and row.quotes) or {}) do
        if q.currency == currency then return q end
    end
    return nil
end

-- Whether the shop buys this currency back at all right now: the server-wide switch and this
-- currency's own cap block, straight from the snapshot (never inferred from a price).
local function buybackRoom(currency)
    local bb = C.shop and C.shop.buyback
    if type(bb) ~= "table" then return nil end
    local by = type(bb.byCurrency) == "table" and bb.byCurrency[currency] or nil
    if bb.enabled ~= true or by == nil or by.enabled ~= true then return nil end
    return by
end

-- One chip per registered currency, built once and shown only where the step offers a choice.
local function newCurrencyChips(owner, onClick)
    local out = {}
    for i, id in ipairs(currencyIds()) do
        local title = currencyLabel(id)
        local b = Button.create(0, 0, textWidth(title) + 22, math.max(CHIP_H, fontH.small + 10),
            title, owner, onClick, "chip")
        b.internal = id
        b.fullTitle = title
        b.coinId = id
        b:setVisible(false)
        owner:addChild(b)
        out[i] = b
    end
    return out
end

-- The chips this step may offer, laid out as one wrapped row under `y`; returns the y below it.
local function placeChips(buttons, x, y, right, gap)
    local cx, cy = x, y
    local h = buttons[1] and buttons[1].height or CHIP_H
    for _, b in ipairs(buttons) do
        if b:getIsVisible() then
            if cx > x and cx + b.width > right then cx = x; cy = cy + h + 4 end
            b:setX(cx); b:setY(cy)
            cx = cx + b.width + 6
        end
    end
    return cy + h + (gap or 0)
end

-- How tall that wrapped row becomes inside `width`, measured before anything is placed.
local function chipsHeight(buttons, x, right)
    local cx, rows = x, 0
    local h = buttons[1] and buttons[1].height or CHIP_H
    for _, b in ipairs(buttons) do
        if b:getIsVisible() then
            if rows == 0 then rows = 1 end
            if cx > x and cx + b.width > right then cx = x; rows = rows + 1 end
            cx = cx + b.width + 6
        end
    end
    if rows == 0 then return 0 end
    return rows * h + (rows - 1) * 4
end


-- ---------- buy dialog ----------
-- Same shape as the admin write dialog (ECAdminPanel Dialog): a panel added to the window,
-- centred over the band the window gave it, swallowing the clicks of the page underneath. What
-- the player decides on is stated outright -- the item line, the server's word, the currency, the
-- count, what the cap leaves, the totals and a confirm that names the consequence -- and every
-- other value of the trade (fullType, limit scope, quotes per currency, weights...) sits in one
-- scrolling reader behind the "spec" chip, collapsed by default. When the band cannot hold the
-- stated lines (a 1000x560 window at the largest UI font) the reader carries all of them, so
-- nothing is ever cut and the trade never runs past the window.
local BuyDialog = ISPanel:derive("MinidoracatEconomyBuyDialog")

function BuyDialog:createChildren()
    local step = math.max(CHIP_H, fontH.medium + 8)
    self.minusButton = Button.create(0, 0, step + 6, step, "-", self, BuyDialog.onStep, "chip")
    self.minusButton.internal = -1
    self:addChild(self.minusButton)
    self.plusButton = Button.create(0, 0, step + 6, step, "+", self, BuyDialog.onStep, "chip")
    self.plusButton.internal = 1
    self:addChild(self.plusButton)
    -- the count can be typed as well (digits only, as many as the largest order the shop allows:
    -- ShopMaxPerOrder tops out at 100), and the chip after the stepper takes the most this order
    -- may carry
    local digits = #tostring(EC.OPTION_BY_KEY.ShopMaxPerOrder.max)
    self.countEntry = U.newEntry(math.max(48, textWidth(string.rep("0", digits)) + 28), step,
        { maxLen = digits, numbers = true, centerNumbers = true })
    self.countEntry._entry.target = self
    self.countEntry._entry.onTextChangeFunction = BuyDialog.onCountTyped
    U.setEntryText(self.countEntry, tostring(self.count or 1))
    self:addChild(self.countEntry)
    local most = getText(T .. "Shop_CountMax")
    self.maxButton = Button.create(0, 0, textWidth(most) + 22, step, most, self, BuyDialog.onMaxCount, "chip")
    self:addChild(self.maxButton)
    local buy = getText(T .. (self.sell and "Shop_SellConfirm" or "Shop_Buy"))
    local bh = math.max(28, fontH.medium + 10)
    self.confirmButton = Button.create(0, 0, math.max(120, textWidth(buy, UIFont.Medium) + 40), bh, buy, self, BuyDialog.onConfirm, "primary")
    self.confirmButton.font = UIFont.Medium
    self:addChild(self.confirmButton)
    local cancel = getText(T .. "Admin_Cancel")
    self.cancelButton = Button.create(0, 0, textWidth(cancel) + 30, bh, cancel, self, BuyDialog.onCancel, "chip")
    self:addChild(self.cancelButton)
    -- The currency of this one order. The player picks it here every time: nothing carries a
    -- choice over from another order, and no page silently spends the wallet the sku happens
    -- to be cheapest in.
    self.currencyButtons = newCurrencyChips(self, BuyDialog.onCurrency)
    -- every other value of the trade, scrolling: shown behind the spec chip, or carrying the
    -- whole summary when the band is too small for the stated lines
    self.summaryBox = newReader(self, 240, fontH.small * 2 + 12)
    local spec = getText(T .. "Shop_Spec")
    self.specButton = Button.create(0, 0, textWidth(spec) + 22, math.max(CHIP_H, fontH.small + 8), spec,
        self, BuyDialog.onSpec, "chip")
    self:addChild(self.specButton)
end

-- This sku's quote in the currency the order is being made in.
function BuyDialog:quote()
    return shopQuote(self.row, self.currency)
end

-- What one lot costs in the chosen currency, or nil when this sku has no such quote at all.
-- nil is not zero: the confirm stays closed and the summary says the currency is not offered.
function BuyDialog:unitPrice()
    local q = self:quote()
    if q == nil or q.enabled ~= true then return nil end
    return q.price
end

-- What one lot is bought back for. The candidate reply is the server's own quote for the very
-- currency this dialog asked about, so it wins over the catalog row it was opened from.
function BuyDialog:unitBid()
    local c = self.cand
    if c ~= nil and c.currency == self.currency and tonumber(c.bidPrice) then
        return math.floor(tonumber(c.bidPrice))
    end
    local q = self:quote()
    if q == nil or q.buyback ~= true then return nil end
    return q.bidPrice
end

-- The currencies this order may be made in: the ones the sku is really quoted in, and for a
-- sale the ones the shop is buying back in right now.
function BuyDialog:offers(id)
    local q = shopQuote(self.row, id)
    if q == nil then return false end
    if self.sell then return q.buyback == true and q.bidPrice ~= nil and buybackRoom(id) ~= nil end
    return q.enabled == true and q.price ~= nil
end

-- An order already on the wire owns this dialog: until the server answers it (or the write
-- times out) the currency, the count, the consent and the revision it was sent with stay
-- exactly as they were sent. Both the mouse and the keyboard land here, so one guard covers
-- both -- the chips are painted disabled as well, but a handler must never rely on that.
function BuyDialog:frozen()
    return self.panel.buyPending ~= nil
end

-- How many lots the player asked for is their own decision, not a side effect of the wallet
-- they pay from: a currency change keeps it. It is only cut when the new currency really
-- allows less, and then the step says so and has to be confirmed again -- never silently.
-- While the allowance is unknown (a sale waiting for its candidates) nothing is cut at all:
-- the confirm simply stays shut until the server has quoted that currency.
function BuyDialog:clampCount()
    local max = self:maxCount()
    if max < 1 or self.count <= max then return end
    self:setCount(max)
    self.requoteRequired = true
    self.message = getText(T .. "Trade_CountClamped", tostring(max))
end

-- The one way a control moves the count: the box always shows the count the order carries.
function BuyDialog:setCount(n)
    self.count = n
    self.countBad = nil
    U.setEntryText(self.countEntry, tostring(n))
end

function BuyDialog:onCurrency(button)
    if self:frozen() or self.currency == button.internal then return end
    self.currency = button.internal
    for _, b in ipairs(self.currencyButtons) do b.active = b.internal == self.currency end
    self.message = nil
    self.mailRequired = nil       -- a consent belongs to one order, not to the dialog
    self.requoteRequired = nil
    if self.sell then
        -- what the backpack is worth is quoted per currency: this is a different question, and
        -- the new caps are not known until it is answered. The count is kept meanwhile.
        self.cand = nil
        self.panel:sendSellCandidates(self)
    else
        -- a purchase share is counted per sku, not per currency, so this usually changes
        -- nothing at all
        self:clampCount()
    end
    self.panel:layoutBuy()
end

-- What this sale still has room for, in the currency it is paid in. The candidate reply states
-- the two money allowances at its top level and the shared unit quota inside its buyback view;
-- an allowance the server did not send is unknown, and unknown is never read as zero.
local function sellRoom(cand, currency)
    if type(cand) ~= "table" then return {} end
    local bb = type(cand.buyback) == "table" and cand.buyback or {}
    local byCurrency = type(bb.byCurrency) == "table" and bb.byCurrency[currency] or nil
    return {
        account = tonumber(cand.accountRemaining)
            or (byCurrency and tonumber(byCurrency.accountRemaining)) or nil,
        server = tonumber(cand.serverRemaining)
            or (byCurrency and tonumber(byCurrency.serverRemaining)) or nil,
        sku = tonumber(bb.skuRemaining),
    }
end

-- Lots per purchase: the server cap, never more items than one order carries (a lot of 20 nails
-- allows 5 of them), and never more than the share the sku has left -- a share that has run out
-- is 0 lots, not one, whichever of the three cap modes counts it. Selling: whole SKU units the
-- backpack holds (the candidate reply is already held to the item ceiling), within every remaining
-- cap the server reported (units for the SKU, coins for the account and the server); 0 when there
-- is nothing to sell.
function BuyDialog:maxCount()
    local max = math.max(1, tonumber(C.shop and C.shop.countMax) or 1)
    local row = self.row
    if self.sell then
        local c = self.cand
        if not c then return 0 end
        local bid = self:unitBid()
        if bid == nil or bid <= 0 then return 0 end
        local unitQty = math.max(1, math.floor(tonumber(c.unitQty) or 1))
        local units = math.floor((tonumber(c.count) or 0) / unitQty)
        local room = sellRoom(c, self.currency)
        bid = math.max(1, math.floor(bid))
        if room.sku ~= nil then units = math.min(units, math.floor(room.sku)) end
        if room.account ~= nil then units = math.min(units, math.floor(room.account / bid)) end
        if room.server ~= nil then units = math.min(units, math.floor(room.server / bid)) end
        return math.max(0, math.min(max, units))
    end
    local itemsMax = tonumber(C.shop and C.shop.itemsMax)
    if itemsMax then
        max = math.min(max, math.floor(itemsMax / math.max(1, math.floor(tonumber(row.qty) or 1))))
    end
    if row.dailyCap > 0 and row.remaining then
        max = math.min(max, math.max(0, math.floor(row.remaining)))
    end
    return max
end

-- nil when this order has no price at all in the chosen currency.
function BuyDialog:total()
    local unit = self.sell and self:unitBid() or self:unitPrice()
    if unit == nil then return nil end
    return self.count * unit
end

function BuyDialog:available()
    local bal = C.wallet and C.wallet.balances and C.wallet.balances[self.currency]
    return bal and tonumber(bal.available) or 0
end

function BuyDialog:onStep(button)
    if self:frozen() then return end
    self:setCount(math.max(1, math.min(self:maxCount(), self.count + button.internal)))
    self.message = nil
    -- a smaller lot may fit again: the consent to park this purchase belongs to one count
    self.mailRequired = nil
end

function BuyDialog:onMaxCount()
    if self:frozen() then return end
    local max = self:maxCount()
    if max < 1 then return end
    self:setCount(max)
    self.message = nil
    self.mailRequired = nil
end

-- A typed count: digits only (the box filters the keyboard, this filters a paste). Past the most
-- this order may carry it is cut to that, in the box as well; an empty box or a zero is no order
-- at all, and the confirm stays shut until the box holds a count again. While the allowance is
-- unknown (a sale waiting for its candidates) the typed count is kept as it is.
function BuyDialog:onCountTyped()
    if self:frozen() then return end
    local raw = string.match(entryText(self.countEntry), "^%s*(.-)%s*$")
    local n = string.match(raw, "^%d+$") and tonumber(raw) or nil
    self.message = nil
    self.mailRequired = nil
    if n == nil or n < 1 then
        self.countBad = true
        return
    end
    local max = self:maxCount()
    if max >= 1 and n > max then
        self:setCount(max)
    else
        self.count = math.floor(n)
        self.countBad = nil
    end
end

-- The room this purchase needs against the room the player has, estimated on this client from
-- the item's own weight (C.deliveryPreview). It walks the container, so it is recomputed when
-- the count moves and never per frame; the server re-checks it before it debits anything, and
-- an item whose weight is unknown here says so instead of quoting a number it invented.
-- Selling has no delivery of its own: the items leave the backpack.
function BuyDialog:refreshPreview()
    if self.sell then self.preview = nil; return end
    local row = self.row
    local qty = math.max(1, math.floor(tonumber(row.qty) or 1)) * self.count
    self.preview = C.deliveryPreview(row.item, qty, row.weight)
end

function BuyDialog:onCancel() self.panel:closeBuy() end
function BuyDialog:onConfirm()
    -- an empty or zero count box is not an order: the confirm is shut, and so is this way in
    if self.countBad then return end
    if self.sell then self.panel:submitSell(self) else self.panel:submitBuy(self) end
end

function BuyDialog:onSpec()
    self.specOpen = not self.specOpen
    self.panel:layoutBuy()
end

-- Live buyback schedule and coin-cap state for this sell dialog's active currency: reads the
-- latest candidate reply when present (its buyback.bs and room), falling back to the catalog
-- snapshot while candidates are loading or after a currency switch.
function BuyDialog:buybackInfo()
    if not self.sell then return nil end
    local c, row, cur = self.cand, self.row, self.currency
    local shop = C.shop
    local hasCand = c ~= nil and c.currency == cur
    local candBb = hasCand and type(c.buyback) == "table" and c.buyback or nil
    local bb = candBb or (shop and shop.buyback)
    local room = hasCand and sellRoom(c, cur) or nil
    local acct, srv, skuRem, bs = nil, nil, nil, nil
    if room ~= nil then
        acct, srv, skuRem = room.account, room.server, room.sku
    elseif row ~= nil then
        skuRem = row.buybackRemaining
    end
    if candBb ~= nil then
        bs = candBb.bs
    elseif row ~= nil then
        bs = row.buybackBs
    end
    local resetMin = (shop and tonumber(shop.resetMinute)) or (row and row.buybackReset)
    local zoneMin = (shop and tonumber(shop.zoneMinutes)) or (row and row.buybackZone)
    return W.buybackInfo({
        bid = self:unitBid(),
        currency = cur,
        buyback = bb,
        accountRemaining = acct,
        serverRemaining = srv,
        skuRemaining = skuRem,
        bs = bs,
        resetMinute = resetMin,
        zoneMinutes = zoneMin,
    })
end

-- A sale's status, boxed under the price (approved design 2026-12-17): what the shop can still take
-- on the left, when the next lots open on the right. A coin cap or a closed buyback is said as
-- itself, never as a full batch; waitClock is when the confirm can open again (nil: unknown).
function BuyDialog:buildStatus(st, width)
    local left, lTok, right, rTok, wait = nil, "text", nil, "text", nil
    local code = st and st.code
    if code == "open" or code == "open_next" or code == "open_all" then
        if st.skuRemaining ~= nil then
            left, lTok = getText(T .. "Shop_SellBatchRoom", tostring(math.max(0, math.floor(st.skuRemaining)))), "accent"
        end
        right = st.textWithZone
    elseif code == "random_wait" or code == "random_done" then
        left, right = st.shortText, st.text
        lTok, rTok = "warn", "textMuted"
    elseif code == "batch_full" or code == "day_full_next_day" or code == "day_full" then
        -- Zero can also mean the first release has not opened yet.
        left, right, rTok = getText(T .. "Shop_SellBatchRoom", "0"), st.textWithZone, "accent"
        if code == "batch_full" then
            right = getText(T .. "Shop_BuybackNext", st.nextClock, tostring(st.nextQty))
            if st.zoneMinutes ~= nil then right = getText(T .. "Paren", right, W.zoneText(st.zoneMinutes)) end
        end
        wait = code == "day_full" and st.resetClock or st.nextClock
    elseif code ~= nil then
        left, lTok = st.textWithZone, "warn"
        if code == "account_cap" or code == "server_cap" then wait = st.resetClock end
    end
    self.statusLeft, self.statusRight, self.waitClock = left, right, wait
    -- one row when both halves fit, else each half wrapped on its own lines (long translations)
    local rows, inner = {}, width - 16
    if left and right and textWidth(left) + 12 + textWidth(right) <= inner then
        rows[1] = { l = left, lt = lTok, r = right, rt = rTok }
    else
        for _, s in ipairs(left and U.wrapText(left, inner) or {}) do rows[#rows + 1] = { l = s, lt = lTok } end
        for _, s in ipairs(right and U.wrapText(right, inner) or {}) do rows[#rows + 1] = { l = s, lt = rTok } end
    end
    self.statusRows = rows
end

-- The values the dialog states outright, rebuilt by every layout and never per frame: the item
-- line, the server's word, what the cap (or the backpack) leaves, the totals block and the
-- confirm label that repeats the consequence. A total that is unknown is said to be unknown.
function BuyDialog:buildFacts(width)
    local row, sell, cur, c = self.row, self.sell == true, self.currency, self.cand
    local unit = sell and self:unitBid() or self:unitPrice()
    local total = self:total()
    local available = self:available()
    self.subText = getText(T .. (sell and "Shop_SellUnitLine" or "Shop_UnitLine"),
        tostring(math.max(1, math.floor(tonumber(row.qty) or 1))), moneyText(unit, cur))
    local remainLines, remainTokens = {}, {}
    local function addRemain(line, tok, ...)
        if line == nil or line == "" then return end
        local limit = ...
        local colorTok = tok or "textMuted"
        for _, part in ipairs(U.wrapText(line, width, limit or math.huge)) do
            remainLines[#remainLines + 1] = part
            remainTokens[#remainTokens + 1] = colorTok
        end
    end
    local bbInfo = sell and self:buybackInfo() or nil
    self.buybackState = bbInfo
    if sell then
        if not c then
            addRemain(getText(T .. "Wallet_Loading"), "textMuted", 2)
        elseif (tonumber(c.count) or 0) < 1 then
            addRemain(getText(T .. "Shop_SellNone"), "textMuted", 2)
        else
            -- what the backpack holds against what of it this order can really take (every cap)
            addRemain(getText(T .. "Shop_SellPackRoom", tostring(math.floor(tonumber(c.count) or 0)),
                tostring(self:maxCount())), "textMuted", 2)
        end
    elseif row.dailyCap > 0 and row.remaining ~= nil then
        addRemain(getText(T .. "Shop_Left_" .. row.dailyCapScope,
            tostring(math.max(0, math.floor(row.remaining)))), "textMuted", 2)
    end
    -- copies the shop takes too, but as a lot of their own (shop.candidates `later`): not refused
    if sell and c and (tonumber(c.later) or 0) > 0 then
        addRemain(getText(T .. "Shop_SellLater", tostring(math.floor(tonumber(c.later)))), "textMuted")
    end
    -- a sale also says, on its face, how many copies the server will not take and why (wrapped,
    -- never cut): the reason a backpack full of apples sells only five is not a spec detail
    if sell and c and type(c.refused) == "table" then
        local refused = {}
        W.sellRefusedLines(c.refused, refused)
        for _, line in ipairs(refused) do addRemain(line, "textMuted") end
    end
    self.remainLines = remainLines
    self.remainTokens = remainTokens
    self:buildStatus(bbInfo, width)
    -- the sale's daily coin room sits under the totals, wrapped (never cut) in a long translation
    self.roomLine, self.roomLines = nil, {}
    if sell and c then
        local room = sellRoom(c, cur)
        self.roomLine = getText(T .. "Shop_SellRoom", amountOrDash(room.account), amountOrDash(room.server))
        self.roomLines = U.wrapText(self.roomLine, width)
    end
    self.cancelLabel = getText(T .. ((sell and bbInfo ~= nil and bbInfo.canSell ~= true) and "Detail_Close" or "Admin_Cancel"))
    local totals = {}
    local function add(labelKey, value, token, coin, full)
        local label = getText(T .. labelKey)
        totals[#totals + 1] = { label = label, value = value, valueW = textWidth(value), token = token,
            coin = coin, full = getText(T .. "Detail_Line", label, full) }
    end
    local after = total and (sell and available + total or available - total) or available
    add(sell and "Shop_SellTotal" or "Shop_Total", total and amountText(total) or getText(T .. "Shop_NoQuote"),
        total and "accent" or "textFaint", total and cur or nil, moneyText(total, cur))
    add("Shop_AfterBalance", amountText(after), after < 0 and "negative" or "text", nil, moneyText(after, cur))
    local p = (not sell) and self.preview or nil
    if p ~= nil then
        -- the backpack line is an estimate (the server re-checks): what does not fit is mailed,
        -- which never blocks the purchase
        local value, token = getText(T .. "Shop_BagUnknown"), "textMuted"
        if p.known == true and p.willMail == true then value, token = getText(T .. "Shop_BagMail"), "warn"
        elseif p.known == true and p.heavy == true then value, token = getText(T .. "Shop_BagHands"), "text"
        elseif p.known == true then
            value, token = getText(T .. "Shop_BagFits", string.format("%.1f", tonumber(p.totalWeight) or 0),
                string.format("%.1f", math.floor((tonumber(p.freeCapacity) or 0) * 10 + 1e-6) / 10)), "positive"
        end
        add("Shop_Bag", value, token, nil, value)
    end
    self.totals = totals
    if bbInfo and (bbInfo.code == "random_wait" or bbInfo.code == "random_done") then
        self.confirmLabel = bbInfo.shortText
    elseif sell and self.waitClock ~= nil then
        self.confirmLabel = getText(T .. "Shop_SellWait", self.waitClock)
    elseif sell then
        self.confirmLabel = (total ~= nil and c ~= nil) and getText(T .. "Shop_SellFor",
            tostring(self.count * math.max(1, math.floor(tonumber(c.unitQty) or 1))), moneyText(total, cur))
            or getText(T .. "Shop_SellConfirm")
    else
        self.confirmLabel = total ~= nil and getText(T .. "Shop_BuyFor", moneyText(total, cur))
            or getText(T .. "Shop_Buy")
    end
end

-- Every other value of this trade, in reading order: what the spec reader holds. The server's
-- word, the count and the totals are stated above it (buildFacts) and only join the reader in
-- the compact layout.
function BuyDialog:summaryLines()
    local out, row, sell = {}, self.row, self.sell == true
    local cur = self.currency
    local curName = currencyLabel(cur)
    local c = self.cand
    out[#out + 1] = row.name
    if row.altName and row.altName ~= row.name then out[#out + 1] = row.altName end
    out[#out + 1] = detailLine("Trade_Currency", curName)
    local unit = sell and self:unitBid() or self:unitPrice()
    if sell then
        -- what the backpack holds and the copies refused are on the dialog's face (buildFacts);
        -- with nothing sellable the spec adds the rule that decides it
        if c and (tonumber(c.count) or 0) < 1 then out[#out + 1] = getText(T .. "Shop_SellRule") end
        out[#out + 1] = detailLine("Shop_Col_Bid", moneyText(unit, cur))
        -- the schedule's word and the reset time; the coin room is stated under the totals
        local st = self.buybackState
        if st ~= nil and st.textWithZone ~= nil then out[#out + 1] = detailLine("Shop_BuybackStatus", st.textWithZone) end
        if st ~= nil and st.resetClock ~= nil and st.zoneMinutes ~= nil then
            out[#out + 1] = getText(T .. "Admin_Shop_SchedReset", st.resetClock, W.zoneText(st.zoneMinutes))
        end
        local sku = c and sellRoom(c, cur).sku
        if sku ~= nil then out[#out + 1] = getText(T .. "Shop_SellRoomSku", tostring(math.floor(sku))) end
    else
        out[#out + 1] = row.qtyText
        out[#out + 1] = detailLine("Shop_Col_Price", moneyText(unit, cur))
        out[#out + 1] = detailLine("Shop_Col_Remaining", row.remainFull)
        -- a limited sku says which count it is limited by and how much of that count is
        -- already spent, so an order is never confirmed against a number the row had to cut
        if row.dailyCap > 0 then
            out[#out + 1] = detailLine("Shop_CapScope", row.capScopeText)
            out[#out + 1] = detailLine("Shop_Used", row.usedText)
        end
        capacityLines(out, self.preview)
    end
    -- every currency this sku is quoted in, so the choice above is made with both prices in view
    out[#out + 1] = ""
    out[#out + 1] = getText(T .. "Shop_Quotes")
    for _, q in ipairs(row.quotes or {}) do
        local line = currencyLabel(q.currency) .. "  "
            .. detailLine("Shop_Col_Price", amountOrDash(q.enabled and q.price or nil))
        if q.buyback then line = line .. "  " .. detailLine("Shop_Col_Bid", amountOrDash(q.bidPrice)) end
        out[#out + 1] = line
    end
    return out
end

-- The values the layout was built from: while none of them has moved, prerender does no work at
-- all; when one has, the dialog is laid out again (the stated lines can change their count).
function BuyDialog:watchMoved()
    local c = self.cand
    local d, e = self.mailRequired == true, nil
    if self.sell then
        -- the reply itself: a new one may move the refused copies without moving the count
        d, e = c or -1, c and c.bidPrice or nil
    end
    local moved = summaryMoved(self, self.count, self:available(), self.message, d, e)
    if self.sumCur ~= self.currency or self.sumRow ~= self.row then moved = true end
    self.sumCur, self.sumRow = self.currency, self.row
    return moved
end

function BuyDialog:syncSummary()
    if self:watchMoved() then self.panel:layoutBuy() end
end

function BuyDialog:layoutInside(maxW, maxH)
    local step = self.minusButton.height
    local w = math.max(340, math.min(maxW, 520))
    local innerW = w - PAD * 2
    local lh = fontH.small + 4
    self.lineH = lh
    self:refreshPreview()
    self:buildFacts(innerW)
    local message = self.message
    local readError = self.cand and self.cand.readError
    if readError and readError ~= message then
        message = message and (message .. "\n" .. readError) or readError
    end
    self.msgLines = message and U.wrapText(message, innerW) or {}
    -- the cancel chip reads "Close" while the sale cannot go through
    local cancel = self.cancelButton
    if cancel.fullTitle ~= self.cancelLabel then
        cancel:setWidth(textWidth(self.cancelLabel) + 30)
        U.setButtonTitle(cancel, self.cancelLabel)
    end
    self.headY = PAD
    self.headH = math.max(ITEM_ICON, fontH.medium + 2 + fontH.small)
    self.titleY = PAD + math.floor((self.headH - fontH.medium - 2 - fontH.small) / 2)
    self.subY = self.titleY + fontH.medium + 2
    local top = PAD + self.headH + PAD
    -- the currency chips: only the currencies this order can really be made in
    local chipsX = PAD + textWidth(getText(T .. "Trade_Currency")) + PAD
    for _, b in ipairs(self.currencyButtons) do b:setVisible(self:offers(b.internal)) end
    local chipsH = chipsHeight(self.currencyButtons, chipsX, w - PAD)
    if chipsH > 0 then chipsH = chipsH + 8 end
    local buttonsH = self.confirmButton.height + PAD
    local msgH = #self.msgLines > 0 and (#self.msgLines * lh + 6) or 0
    local statusH = #self.statusRows > 0 and (#self.statusRows * lh + 20) or 0
    local totalsH = (#self.totals + #self.roomLines) * lh + 10
    local spec = self.specButton
    -- the spec chip shares the action row (approved design) only while the whole confirm label
    -- still fits beside it; otherwise it keeps its own row above the actions
    local specInline = spec.width + PAD + cancel.width + 8 + textWidth(self.confirmLabel, UIFont.Medium) + 40 <= innerW
    local specH = specInline and 0 or spec.height + 8
    local stated = top + msgH + chipsH + statusH + step + 6 + #self.remainLines * lh + totalsH + specH + buttonsH
    local minBox = fontH.small + 12
    local lines = self:summaryLines()
    self.compact = stated > maxH or (self.specOpen == true and stated + minBox + 6 > maxH)
    local box = self.summaryBox
    box:setX(PAD); box:setWidth(innerW)
    local y = top
    if self.compact then
        -- the band is too small for the stated lines: the reader carries them, first, ahead of
        -- the spec, and only the controls stay outside it
        local all = {}
        -- the message as written: the reader wraps it to its own width (msgLines would be cut twice)
        if message then all[#all + 1] = message; all[#all + 1] = "" end
        if self.statusLeft then all[#all + 1] = self.statusLeft end
        if self.statusRight then all[#all + 1] = self.statusRight end
        for _, s in ipairs(self.remainLines) do all[#all + 1] = s end
        for _, t in ipairs(self.totals) do all[#all + 1] = t.full end
        if self.roomLine then all[#all + 1] = self.roomLine end
        all[#all + 1] = ""
        for _, s in ipairs(lines) do all[#all + 1] = s end
        lines = all
        local room = maxH - y - (PAD + chipsH + step + 8 + buttonsH)
        box:setY(y)
        box:setHeight(math.max(minBox, math.min(readerHeight(lines, innerW), room)))
        y = y + box.height + PAD
    else
        self.msgY = y
        y = y + msgH
    end
    self.curY = nil
    if chipsH > 0 then
        self.curY = y
        self.curLabelW = chipsX - PAD * 2
        y = placeChips(self.currencyButtons, chipsX, y, w - PAD, 8)
    end
    if not self.compact then
        self.statusY = y
        y = y + statusH
    end
    self.countY = y
    -- the stepper row keeps the right edge, [-] [box] [+] [Max], and the label whatever is left of
    -- the row: a wide translation at the largest font is cut, never painted over the controls
    local most, field = self.maxButton, self.countEntry
    most:setX(w - PAD - most.width); most:setY(y)
    self.plusButton:setX(most.x - 6 - self.plusButton.width)
    self.plusButton:setY(y)
    field:setX(self.plusButton.x - 4 - field.width); field:setY(y)
    self.minusButton:setX(field.x - 4 - self.minusButton.width)
    self.minusButton:setY(y)
    self.countLabelW = math.max(0, self.minusButton.x - PAD * 2)
    y = y + step + 6
    spec:setVisible(not self.compact)
    spec.active = self.specOpen == true
    if self.compact then
        y = y + 2
    else
        self.remainY = y
        y = y + #self.remainLines * lh
        self.totalsY = y + 6
        y = y + totalsH
        if not specInline then
            spec:setX(PAD); spec:setY(y)
            y = y + specH
        end
        if self.specOpen == true then
            box:setY(y)
            box:setHeight(math.max(minBox, math.min(readerHeight(lines, innerW), maxH - y - buttonsH - 6)))
            y = y + box.height + 8
        end
    end
    local showBox = self.compact or self.specOpen == true
    if not showBox then pcall(function() box:unfocus() end) end
    box:setVisible(showBox)
    setSummary(self, lines)
    self.buttonY = y
    self:setWidth(w)
    self:setHeight(y + buttonsH)
    -- the confirm repeats what the press does ("Buy for 12 coins"); it gives way to the cancel
    -- chip before it would ever run past the dialog, and a cut label keeps its tooltip
    local confirm = self.confirmButton
    confirm:setWidth(math.max(120, math.min(textWidth(self.confirmLabel, UIFont.Medium) + 40,
        w - PAD * 3 - cancel.width)))
    U.setButtonTitle(confirm, self.confirmLabel, UIFont.Medium)
    confirm:setX(w - PAD - confirm.width)
    confirm:setY(self.buttonY)
    cancel:setX(confirm.x - 8 - cancel.width)
    cancel:setY(self.buttonY)
    if specInline and not self.compact then
        spec:setX(PAD); spec:setY(self.buttonY + math.floor((confirm.height - spec.height) / 2))
    end
    self:watchMoved()      -- prime the change guard with the values this layout was built from
end

function BuyDialog:keyboardTargets()
    local out = {
        { kind = "group", controls = self.currencyButtons, label = getText(T .. "Trade_Currency") },
        { kind = "entry", control = self.countEntry._entry, frame = self.countEntry,
            label = getText(T .. (self.sell and "Shop_SellUnits" or "Shop_Count")) },
        { kind = "group", controls = { self.minusButton, self.plusButton, self.maxButton }, label = getText(T .. "Market_Col_Qty") },
    }
    if self.specButton:getIsVisible() then
        out[#out + 1] = { kind = "button", control = self.specButton, label = getText(T .. "Shop_Spec") }
    end
    -- the reader holds the rest of the trade: the ring scrolls it, and never focuses it
    if self.summaryBox:getIsVisible() then
        out[#out + 1] = { kind = "scroll", control = self.summaryBox, focusable = false, label = getText(T .. "Kb_Detail") }
    end
    out[#out + 1] = { kind = "group", controls = { self.confirmButton, self.cancelButton }, label = getText(T .. "Kb_Dialog_Actions") }
    return out
end

function BuyDialog:prerender()
    local row = self.row
    local sell = self.sell == true
    local max = self:maxCount()
    -- A cut is a change to the order, so it goes through clampCount (which says so and asks
    -- for the confirm again). While the allowance is unknown -- a sale whose candidates have
    -- not answered yet -- the count the player asked for is left exactly as it is.
    if max >= 1 then
        self:clampCount()
        if self.count < 1 then self:setCount(1) end
    elseif sell and self.cand ~= nil and self.count ~= 0 and not self:frozen() then
        -- a sale the server has quoted at no lots reads 0; the first lot that opens puts 1 back
        self:setCount(0)
    end
    -- a moved value lays the dialog out again before anything of it is painted
    self:syncSummary()
    local w, h = self.width, self.height
    fill(self, 0, 0, w, h, "surface")
    border(self, 0, 0, w, h, "accent")
    drawIcon(self, row.texture, PAD, self.headY + math.floor((self.headH - ITEM_ICON) / 2), ITEM_ICON)
    local tx = PAD + ITEM_ICON + PAD
    text(self, fitText(getText(T .. (sell and "Shop_SellTitle" or "Shop_BuyTitle"), row.name),
        w - tx - PAD, UIFont.Medium), tx, self.titleY, "text", UIFont.Medium)
    text(self, fitText(self.subText, w - tx - PAD), tx, self.subY, "textMuted")
    local lh = self.lineH
    if not self.compact then
        for i = 1, #self.msgLines do text(self, self.msgLines[i], PAD, self.msgY + (i - 1) * lh, "warn") end
        local rows = self.statusRows
        if #rows > 0 then
            border(self, PAD, self.statusY, w - PAD * 2, #rows * lh + 12, "border")
            for i = 1, #rows do
                local r, ry = rows[i], self.statusY + 6 + (i - 1) * lh
                text(self, r.l, PAD + 8, ry, r.lt)
                if r.r then textRight(self, r.r, w - PAD - 8, ry, r.rt) end
            end
        end
        for i = 1, #self.remainLines do
            local tok = (self.remainTokens and self.remainTokens[i]) or "textMuted"
            text(self, self.remainLines[i], PAD, self.remainY + (i - 1) * lh, tok)
        end
        fill(self, PAD, self.totalsY - 5, w - PAD * 2, 1, "border")
        local coinS = fontH.small
        for i = 1, #self.totals do
            local t = self.totals[i]
            local ty = self.totalsY + (i - 1) * lh
            -- a long label gives way to its value, never painted under it
            text(self, fitText(t.label, w - PAD * 2 - t.valueW - (t.coin and coinS + 4 or 0) - 8), PAD, ty, "textMuted")
            textRight(self, t.value, w - PAD, ty, t.token)
            if t.coin then U.drawCoin(self, t.coin, w - PAD - t.valueW - coinS - 4, ty, coinS) end
        end
        local roomY = self.totalsY + #self.totals * lh
        for i = 1, #self.roomLines do text(self, self.roomLines[i], PAD, roomY + (i - 1) * lh, "textMuted") end
    end
    local stepH = self.minusButton.height
    if self.curY then
        text(self, fitText(getText(T .. "Trade_Currency"), self.curLabelW), PAD,
            self.curY + math.floor((self.currencyButtons[1].height - fontH.small) / 2), "textMuted")
    end
    text(self, fitText(getText(T .. (sell and "Shop_SellUnits" or "Shop_Count")), self.countLabelW),
        PAD, self.countY + math.floor((stepH - fontH.small) / 2), "textMuted")
    local total = self:total()
    local after = total and (sell and (self:available() + total) or (self:available() - total)) or nil
    local pending = self.panel.buyPending ~= nil
    self.minusButton:setEnable(self.count > 1 and not pending)
    self.plusButton:setEnable(self.count < max and not pending)
    self.maxButton:setEnable(max >= 1 and (self.count < max or self.countBad == true) and not pending)
    U.setEntryEditable(self.countEntry, not pending and not (sell and self.cand ~= nil and max < 1))
    -- the order on the wire owns the currency too: the chips read as shut while it is out
    for _, b in ipairs(self.currencyButtons) do b:setEnable(not pending) end
    -- A fresh zero allowance disables confirmation even if this dialog was already open.
    -- a sale also needs the shop's own word that it is buying now (switch, coin room, batch)
    local canSell = not sell or (self.buybackState ~= nil and self.buybackState.canSell == true)
    local ok = canSell and total ~= nil and max >= 1 and self.count >= 1 and not self.countBad and (sell or after >= 0)
    self.confirmButton:setEnable(ok and not pending and self.panel:tradeAllowed())
    if not self.confirmButton.autoTooltip then
        local tip = nil
        if sell and not ok and self.buybackState ~= nil and self.buybackState.canSell ~= true then
            tip = self.buybackState.textWithZone or self.buybackState.text
        end
        self.confirmButton.tooltip = tip
    end
end

function BuyDialog:render() end

-- the page underneath must not be operable while the dialog is open
function BuyDialog:onMouseDown() return true end
function BuyDialog:onMouseUp() return true end
function BuyDialog:onMouseMove() return true end

-- ---------- market / auction dialog ----------
-- Same shape as BuyDialog (a child panel centred over the content, swallowing the page's
-- clicks), with every step of both trade pages on one panel: the purchase, the cancel
-- confirmation, the backpack picker and the pricing step the picker hands over to (the picker
-- switches its own content instead of stacking a second dialog on top of itself), plus the
-- auction bid, the auction create step the same picker hands over to, and its cancel.
local MarketDialog = ISPanel:derive("MinidoracatEconomyMarketDialog")

-- The durations offered when the sandbox range allows them; a range that holds none of them
-- (a server that only permits 10..30 h, say, still keeps 12 and 24) falls back to its bounds.
-- Any other length is typed in minutes in the field under the chips.
local HOUR_PRESETS = { 1, 2, 3, 6, 12, 24, 48, 72 }
local HOUR_DEFAULT = 24

-- A duration as the summary names it: whole hours as hours, anything else as hours and minutes.
local function durationLabel(minutes)
    if minutes % 60 == 0 then return getText(T .. "Auction_Hours", tostring(math.floor(minutes / 60))) end
    return U.durationText(minutes * 60000)
end

local function hourChoices(minH, maxH)
    local out = {}
    for _, hrs in ipairs(HOUR_PRESETS) do
        if hrs >= minH and hrs <= maxH then out[#out + 1] = hrs end
    end
    if #out == 0 then
        out[1] = minH
        if maxH > minH then out[2] = maxH end
    end
    return out
end

-- the auction steps confirm through Panel:submitAuction, the market ones through submitMarket
local AUCTION_MODES = { bid = true, auction = true, acancel = true }

local function confirmLabel(mode)
    if mode == "buy" then return getText(T .. "Market_Buy") end
    if mode == "cancel" then return getText(T .. "Market_Cancel") end
    if mode == "price" then return getText(T .. "Market_List") end
    if mode == "bid" then return getText(T .. "Auction_Bid") end
    if mode == "auction" then return getText(T .. "Auction_Create") end
    if mode == "acancel" then return getText(T .. "Auction_CancelTitle") end
    return nil     -- the picker confirms by picking a row
end

-- A cancel step's close button says what it keeps: "Keep listing" beside "Cancel listing", never
-- two buttons that both start with "Cancel".
local CLOSE_KEYS = { cancel = "Market_Keep", acancel = "Auction_Keep" }
local function closeLabel(mode)
    return getText(T .. (CLOSE_KEYS[mode] or "Admin_Cancel"))
end

-- The picker's status over two lines: what does not fit the first runs on into the second (cut
-- there if it must be), and a Latin word is not split when the first line has a space to break
-- at. CJK has no spaces and breaks at the character, as U.wrapText does.
local function isLatin(c) return c ~= nil and ((c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)) end
local function statusLines(status, width)
    local first = U.wrapText(status, width, 1)[1] or ""
    if #first >= #status then return first, nil end
    if isLatin(string.byte(status, #first)) and isLatin(string.byte(status, #first + 1)) then
        local space = string.find(first, " [^ ]*$")
        if space and space > 1 then first = string.sub(first, 1, space - 1) end
    end
    local rest = string.gsub(string.sub(status, #first + 1), "^%s+", "")
    return first, fitText(rest, width)
end

function MarketDialog:createChildren()
    local bh = math.max(28, fontH.medium + 10)
    self.confirmButton = Button.create(0, 0, 120, bh, confirmLabel("buy"), self, MarketDialog.onConfirm, "primary")
    self.confirmButton.font = UIFont.Medium
    self:addChild(self.confirmButton)
    local cancel = getText(T .. "Admin_Cancel")
    self.cancelButton = Button.create(0, 0, textWidth(cancel) + 30, bh, cancel, self, MarketDialog.onCancel, "chip")
    self:addChild(self.cancelButton)
    -- The currency a new listing or auction is priced in. The seller fixes it here, once, and
    -- the server keeps it on the record from then on; the buy and bid steps have no chips at
    -- all, because a buyer never picks the currency of somebody else's listing.
    self.currencyButtons = newCurrencyChips(self, MarketDialog.onCurrency)
    -- every value of the step, scrolling: a 1000x560 window at the largest UI font has no room
    -- to stack them as lines, and none of them may be cut
    self.summaryBox = newReader(self, 240, fontH.small * 2 + 12)
    self.priceEntry = newEntry(140, math.max(26, fontH.small + 12), nil, true)
    self.priceEntry._entry.target = self
    self.priceEntry._entry.onTextChangeFunction = MarketDialog.onPriceChanged
    self:addChild(self.priceEntry)
    -- the lot size: only shown when the picked row carries more than one item
    self.qtyEntry = newEntry(140, math.max(26, fontH.small + 12), nil, true)
    self.qtyEntry._entry.target = self
    self.qtyEntry._entry.onTextChangeFunction = MarketDialog.onPriceChanged
    self:addChild(self.qtyEntry)
    local only = getText(T .. "Market_OnlyListable")
    self.onlyButton = Button.create(0, 0, textWidth(only) + 30, math.max(CHIP_H, fontH.small + 10),
        only, self, MarketDialog.onOnlyListable, "chip")
    self.pickFilter = "listable"         -- the backpack is mostly unlistable: start on the useful half
    self.onlyButton.active = true
    self:addChild(self.onlyButton)
    -- listing requests (shown while the server's are open): the blocked items a request could
    -- open, and the way to every request
    local asks = getText(T .. "Request_Filter", "0")
    self.requestButton = Button.create(0, 0, textWidth(asks) + 30, self.onlyButton.height, asks, self,
        MarketDialog.onRequestable, "chip")
    self.requestButton.fullTitle = asks
    self:addChild(self.requestButton)
    self.filterButtons = { listable = self.onlyButton, requestable = self.requestButton }
    self.boardButton = Button.create(0, 0, 60, CHIP_H, "", self, MarketDialog.onBoard, "chip")
    self:addChild(self.boardButton)
    -- auction duration chips: one per preset, retitled when the create step opens (the sandbox
    -- range decides which of them exist, so they are built once and hidden until then)
    self.hourButtons = {}
    for i = 1, #HOUR_PRESETS do
        local b = Button.create(0, 0, 60, math.max(CHIP_H, fontH.small + 10), "", self, MarketDialog.onHours, "chip")
        b:setVisible(false)
        self:addChild(b)
        self.hourButtons[i] = b
    end
    -- the duration in minutes, for a length no chip offers; typing here deselects the chips
    self.minutesEntry = newEntry(140, math.max(26, fontH.small + 12), nil, true)
    self.minutesEntry._entry.target = self
    self.minutesEntry._entry.onTextChangeFunction = MarketDialog.onMinutesChanged
    self:addChild(self.minutesEntry)
    local tw, th = tileSize()
    self.pickList = U.newTable(CandidateCell, th)
    self.pickList.cols.tileW, self.pickList.cols.tileH = tw, th
    -- VirtualList hands onSelect the row (a whole strip of tiles) and no x, so the tile is
    -- resolved here from the click's own x; the scrollbar keeps the framework's handler.
    local scrollDown = self.pickList.onMouseDown
    self.pickList.onMouseDown = function(list, x, y)
        local e = W.tileAt(list, x, y)
        if e then
            self.panel:onCandidate(e)
            return true
        end
        return scrollDown(list, x, y)
    end
    -- This grid uses the same list focus and held-key ledger as every other table: the engine asks
    -- the focused control's onFocusKey first, so the grid owns the arrows and Enter here
    -- (W.gridFocusKey, shared with the item pages' grids).
    self.pickList.onFocusKey = function(list, key)
        local taken, candidate = W.gridFocusKey(list, key)
        if candidate then self.panel:onCandidate(candidate) end
        return taken
    end
    self:addChild(self.pickList)
end

-- The seller picked the currency of the listing they are creating. It is fixed on the record
-- the moment the server accepts it, so nothing after this step may change it -- and once the
-- write is on the wire the choice is frozen until it answers, for the keyboard as well as the
-- mouse (the chips are painted disabled too, but a handler never relies on the paint).
function MarketDialog:onCurrency(button)
    if self.panel.marketPending ~= nil or self.currency == button.internal then return end
    self.currency = button.internal
    for _, b in ipairs(self.currencyButtons) do b.active = b.internal == self.currency end
    self.message = nil
    self.panel:layoutDialog(self)
end

-- The currency this step really trades in: a buy or a bid is the record's own (a buyer never
-- picks it), everything else is the seller's choice above.
function MarketDialog:activeCurrency()
    if self.row ~= nil then return self.row.currency end
    return self.currency
end


function MarketDialog:onCancel() self.panel:closeMarketDialog() end
function MarketDialog:onConfirm()
    if AUCTION_MODES[self.mode] then self.panel:submitAuction(self) else self.panel:submitMarket(self) end
end

function MarketDialog:keyboardTargets()
    local out = {}
    if self.pickList:getIsVisible() then
        -- no label: the framework draws a list's label as a caption right under the ring
        -- (Focus.drawCaption), which is where the status line reads the focused tile out
        out[#out + 1] = { kind = "list", control = self.pickList }
        out[#out + 1] = { kind = "button", control = self.onlyButton, label = self.onlyButton.fullTitle }
        out[#out + 1] = { kind = "button", control = self.requestButton, label = self.requestButton.fullTitle }
    else
        -- the reader holds every value of this step: the ring scrolls it, and never focuses it
        out[#out + 1] = { kind = "scroll", control = self.summaryBox, focusable = false,
            label = getText(T .. "Kb_Detail") }
    end
    if self.qtyEntry:getIsVisible() then
        out[#out + 1] = { kind = "entry", control = self.qtyEntry._entry, frame = self.qtyEntry,
            label = getText(T .. "Market_Col_Qty") }
    end
    if self.priceEntry:getIsVisible() then
        out[#out + 1] = { kind = "entry", control = self.priceEntry._entry, frame = self.priceEntry,
            label = getText(T .. "Market_Col_LotPrice") }
    end
    -- the currency chips are drawn under the price: Tab reaches them in that order
    out[#out + 1] = { kind = "group", controls = self.currencyButtons,
        label = getText(T .. "Trade_Currency") }
    if #self.hourButtons > 0 then
        out[#out + 1] = { kind = "group", controls = self.hourButtons, label = getText(T .. "Auction_Duration") }
    end
    if self.minutesEntry:getIsVisible() then
        out[#out + 1] = { kind = "entry", control = self.minutesEntry._entry, frame = self.minutesEntry,
            label = getText(T .. "Auction_CustomMinutes") }
    end
    out[#out + 1] = { kind = "group", controls = { self.boardButton, self.confirmButton, self.cancelButton },
        label = getText(T .. "Kb_Dialog_Actions") }
    return out
end

-- A chip is the duration until something is typed into the minutes field: picking one empties
-- the field, and the chip lights only while the field is empty.
function MarketDialog:syncHourChips()
    local custom = entryText(self.minutesEntry) ~= ""
    for _, b in ipairs(self.hourButtons) do b.active = not custom and b.internal == self.hours end
end

function MarketDialog:onHours(button)
    if self.panel.marketPending ~= nil then return end
    self.hours = button.internal
    U.setEntryText(self.minutesEntry, "")
    self:syncHourChips()
    self.message = nil
end

function MarketDialog:onMinutesChanged()
    self:syncHourChips()
    self.message = nil
end

-- The create step opens: build the chip set the sandbox range allows and preselect the one
-- closest to a day (the duration a player picks by default on every auction house there is).
function MarketDialog:setHourRange(minH, maxH)
    local choices = hourChoices(minH, maxH)
    local best = choices[1]
    for _, hrs in ipairs(choices) do
        if math.abs(hrs - HOUR_DEFAULT) < math.abs(best - HOUR_DEFAULT) then best = hrs end
    end
    self.hours = best
    U.setEntryText(self.minutesEntry, "")
    for i, b in ipairs(self.hourButtons) do
        b.internal = choices[i]
        if b.internal then
            local title = getText(T .. "Auction_Hours", tostring(b.internal))
            b:setTitle(title)
            b:setWidth(textWidth(title) + 22)
        end
    end
    self:syncHourChips()
end

-- The duration to send, in minutes: what the field holds once anything is typed (nil while that
-- is not a whole number), otherwise the chip.
function MarketDialog:minutesValue()
    local raw = string.match(entryText(self.minutesEntry), "^%s*(.-)%s*$")
    if raw == "" then return self.hours and self.hours * 60 or nil end
    if not string.match(raw, "^%d+$") then return nil end
    local n = tonumber(raw)
    if not n or n <= 0 then return nil end
    return math.floor(n)
end
function MarketDialog:onPriceChanged() self.message = nil end

-- `id`: "listable", "requestable" (listing requests) or "all". Each chip toggles its own filter
-- against "all".
function MarketDialog:setPickFilter(id)
    self.pickFilter = id
    self.onlyButton.active = id == "listable"
    self.requestButton.active = id == "requestable"
    self.pickNote = nil
    self:rebuildGrid()
end

function MarketDialog:onOnlyListable()
    self:setPickFilter(self.pickFilter == "listable" and "all" or "listable")
end

function MarketDialog:onRequestable()
    self:setPickFilter(self.pickFilter == "requestable" and "all" or "requestable")
end

function MarketDialog:onBoard()
    local unread = math.floor(tonumber(C.listingInfo and C.listingInfo.unread) or 0)
    self.panel:openRequests({ tab = unread > 0 and "mine" or "pending", forAuction = self.forAuction })
end

-- Candidates -> strips of gridCols tiles, dropping the unlistable ones while the filter is on.
-- Called on a fresh snapshot, on the filter chip, and when a resize changes the column count.
local function listable(e) return e.ok end
local FILTERS = { listable = listable, requestable = W.requestRow }

function MarketDialog:rebuildGrid()
    local rows = self.panel.candidateRows or {}
    local count, asks = 0, 0
    for i = 1, #rows do
        if rows[i].ok then count = count + 1 end
        if W.requestRow(rows[i]) then asks = asks + 1 end
    end
    -- the requests closed under an open picker: their filter goes with them
    if self.pickFilter == "requestable" and not C.listingOpen() then
        self.pickFilter, self.requestButton.active, self.onlyButton.active = "all", false, false
    end
    local grid, shown = W.gridStrips(rows, self.gridCols, FILTERS[self.pickFilter])
    self.candTotal, self.candListable, self.candShown = #rows, count, shown
    self.pickList:setItems(grid)
    local title = getText(T .. "Request_Filter", tostring(asks))
    if self.requestButton.fullTitle ~= title then
        self.requestButton.fullTitle = title
        self.requestButton:setWidth(textWidth(title) + 30)
        U.setButtonTitle(self.requestButton, title)
    end
end

-- Whole numbers only: the entry filters the keyboard, this filters a paste.
function MarketDialog:priceValue()
    local raw = string.match(entryText(self.priceEntry), "^%s*(.-)%s*$")
    if not string.match(raw, "^%d+$") then return nil end
    local n = tonumber(raw)
    if not n or n <= 0 then return nil end
    return math.floor(n)
end

-- The lot size to list, 1..count. nil = not a usable number: the confirm stays closed instead
-- of the server refusing a request the client could already tell was wrong.
function MarketDialog:lotCount()
    return (self.cand and self.cand.count) or 1
end

function MarketDialog:qtyValue()
    local max = self:lotCount()
    if max <= 1 then return 1 end
    local raw = string.match(entryText(self.qtyEntry), "^%s*(.-)%s*$")
    if not string.match(raw, "^%d+$") then return nil end
    local n = tonumber(raw)
    if not n or n < 1 or n > max then return nil end
    return math.floor(n)
end

function MarketDialog:available()
    local bal = C.wallet and C.wallet.balances and C.wallet.balances[self:activeCurrency()]
    return bal and tonumber(bal.available) or 0
end

-- Raising an own leading bid only reserves the difference: the server holds the first amount
-- already (ECAuction.bid takes `delta` off the available balance, not the whole new bid).
function MarketDialog:bidReserve(amount)
    local row = self.row
    local held = (row and row.leading and tonumber(row.bid)) or 0
    return math.max(0, amount - held)
end

-- ----- the price reference (market.priceRef) -----
-- The pricing step asks once per item what it really sold for over the last 30 days and states
-- it on one line under the price. A public, cache-only read: one in flight, the next never inside
-- the server's 500 ms command window -- counted from the previous answer (or timeout), not its
-- send, since a stalled server answers late and a read sent right then would be dropped -- and an
-- answer for an item (or a dialog) the player has moved past is dropped. The newest "ready"
-- answer is kept, so reopening the same item asks nothing.
local REF_GAP_MS = 650
local REF_TIMEOUT_MS = 8000
local REF_RETRY_MS = 15000   -- a "preparing" answer is asked again this often while the step is open
local refSent = nil           -- { id, at } of the read on the wire (module-wide: one server window)
local refDoneAt = nil         -- when that read was answered or given up on
local refDialog = nil         -- the dialog whose read is in flight
local refLast = nil           -- the newest ready answer

function MarketDialog:wantPriceRef(item)
    if item == self.refItem then return end
    self.refItem, self.refId = item, nil
    self.ref = (refLast and refLast.item == item) and refLast or nil
end

-- Called every frame of the pricing step; returns at once unless a read is owed. A "ready"
-- answer is final for the item; a "preparing" one (the server's scan has not finished) is
-- asked again now and then, so the line fills in without reopening the dialog.
function MarketDialog:pumpPriceRef()
    if self.refItem == nil then return end
    local now = EC.now()
    local ref = self.ref
    if ref ~= nil and (ref.state == "ready" or now - (self.refAt or 0) < REF_RETRY_MS) then return end
    if self.refId ~= nil and now - self.refAt < REF_TIMEOUT_MS then return end
    if refSent ~= nil and now - refSent.at >= REF_TIMEOUT_MS then refSent, refDoneAt = nil, now end
    if refSent ~= nil or (refDoneAt ~= nil and now - refDoneAt < REF_GAP_MS) then return end
    self.refAt = now
    self.refId = C.newRequestId()
    refDialog, refSent = self, { id = self.refId, at = now }
    C.requestPriceRef(self.refItem, self.refId)
end

-- The line itself, in the currency this step prices in; nil while the answer is on its way.
-- The numbers are per unit, and the price field holds the whole lot: a lot says so.
function MarketDialog:priceRefText()
    local ref = self.ref
    if ref == nil then return nil end
    if ref.state ~= "ready" then return getText(T .. "PriceRef_Preparing") end
    local by = type(ref.byCurrency) == "table" and ref.byCurrency[self:activeCurrency()]
    local n = type(by) == "table" and tonumber(by.n) or 0
    if n <= 0 or tonumber(by.median) == nil then return getText(T .. "PriceRef_None") end
    return getText(T .. (self:lotCount() > 1 and "PriceRef_LineLot" or "PriceRef_Line"),
        tostring(tonumber(ref.days) or 30), amountText(n), amountText(by.median),
        amountText(by.lo or by.median), amountText(by.hi or by.median))
end

C.onMarket(function(kind, args)
    if kind ~= "priceRef" or type(args) ~= "table" then return end
    if refSent ~= nil and args.requestId == refSent.id then refSent, refDoneAt = nil, EC.now() end
    local dlg = refDialog
    if dlg == nil or args.requestId == nil or args.requestId ~= dlg.refId then return end
    refDialog, dlg.refId = nil, nil
    if args.state == "ready" then refLast = args end
    if dlg.panel.marketDialog ~= dlg then return end     -- closed: the answer is dropped
    dlg.ref = args
    dlg.panel:layoutDialog(dlg)
end)

-- A listing's item lines in a confirmation: the row's status line, or - for a unique item whose mod
-- words it (row.viewLines, W.viewLines) - each of those lines, then the seller when `seller` is
-- given (the auction status line carried it) and the state alone (row.stateText).
local function itemLines(out, row, seller)
    if row.viewLines == nil then
        if row.statusText then out[#out + 1] = row.statusText end
        return
    end
    for _, line in ipairs(row.viewLines) do out[#out + 1] = line end
    if seller then out[#out + 1] = getText(T .. "Market_BuyFrom", seller) end
    if row.stateText then out[#out + 1] = row.stateText end
end

-- Every value this step trades on, in reading order. The server's refusal comes first: the
-- reader scrolls back to the top whenever its text changes, so it is the line the player lands
-- on. Built when one of those values moves (syncSummary), never per frame.
function MarketDialog:summaryLines()
    local out, mode, panel = {}, self.mode, self.panel
    local info = panel.marketInfo or {}
    local currency = self:activeCurrency()
    local cur = currencyLabel(currency)
    if self.message then out[#out + 1] = self.message; out[#out + 1] = "" end
    -- Which currency this step moves, always spelled out: a buy or a bid reads the record's own
    -- (and a record that carries none is refused rather than guessed at), a new listing reads
    -- the seller's choice above.
    out[#out + 1] = detailLine("Trade_Currency", cur)
    -- a step that moves money and has no currency cannot go out, and says so; a withdrawal
    -- can, so it is not warned about something that does not stop it
    if currency == nil and mode ~= "cancel" and mode ~= "acancel" then
        out[#out + 1] = getText(T .. "Market_CurrencyMissing")
    end
    if mode == "buy" then
        local row = self.row
        out[#out + 1] = row.lotName
        if row.altName and row.altName ~= row.name then out[#out + 1] = row.altName end
        itemLines(out, row)
        out[#out + 1] = getText(T .. "Market_BuyFrom", row.seller)
        out[#out + 1] = detailLine("Market_Col_Qty", tostring(row.qty))
        out[#out + 1] = detailLine("Market_Col_Expires", row.expiresText)
        out[#out + 1] = detailLine("Market_YouPay", amountText(row.price) .. " " .. cur)
        out[#out + 1] = detailLine("Shop_AfterBalance", amountText(self:available() - row.price) .. " " .. cur)
        capacityLines(out, self.preview)
    elseif mode == "cancel" then
        local row = self.row
        out[#out + 1] = row.nameText
        out[#out + 1] = detailLine("Market_Col_Qty", tostring(row.qty))
        out[#out + 1] = detailLine("Market_Col_LotPrice", row.priceText .. " " .. cur)
        out[#out + 1] = getText(T .. "Market_CancelConfirm", row.name)
    elseif mode == "acancel" then
        local row = self.row
        out[#out + 1] = row.nameText
        out[#out + 1] = detailLine("Auction_Col_Bid", row.priceText .. " " .. cur)
        out[#out + 1] = detailLine("Auction_Col_Bids", row.bidsText)
        out[#out + 1] = detailLine("Auction_Col_Ends", row.expiresText)
        out[#out + 1] = getText(T .. "Auction_CancelHint")
    elseif mode == "bid" then
        local row = self.row
        local amount = self:priceValue() or 0
        local reserve = self:bidReserve(amount)
        out[#out + 1] = row.nameText
        if row.altName and row.altName ~= row.name then out[#out + 1] = row.altName end
        itemLines(out, row, row.seller)
        out[#out + 1] = detailLine("Auction_Col_Bid", row.priceText .. " " .. cur)
        out[#out + 1] = detailLine("Auction_Col_Bids", row.bidsText)
        out[#out + 1] = detailLine("Auction_Col_Ends", row.expiresText)
        out[#out + 1] = getText(T .. "Auction_MinNext", amountText(row.minNext))
        out[#out + 1] = detailLine("Auction_YourBid", amountText(amount) .. " " .. cur)
        out[#out + 1] = detailLine("Auction_WillReserve", amountText(reserve) .. " " .. cur)
        out[#out + 1] = detailLine("Shop_AfterBalance", amountText(self:available() - reserve) .. " " .. cur)
    else
        -- the pricing step the picker handed over to: what is being listed, what the server
        -- allows, and what this price costs and pays out
        local cand = self.cand or {}
        local count = self:lotCount()
        local price = self:priceValue() or 0
        out[#out + 1] = count > 1 and (tostring(cand.name) .. " " .. tostring(cand.qtyText)) or tostring(cand.name)
        -- the candidate's detail line already starts with "name (alias)"
        if cand.detailText and cand.detailText ~= "" then out[#out + 1] = cand.detailText
        elseif cand.altName and cand.altName ~= cand.name then out[#out + 1] = cand.altName end
        -- each value carries its allowed range in brackets (Paren: full-width in CH/CN/JP): one
        -- label, one meaning
        local qtyText = tostring(self:qtyValue() or 0)
        if count > 1 then qtyText = getText(T .. "Paren", qtyText, getText(T .. "Market_QtyHint", tostring(count), tostring(count))) end
        out[#out + 1] = detailLine("Market_Qty", qtyText)
        local range = getText(T .. "Market_PriceHint", amountText(info.priceMin), amountText(info.priceMax))
        out[#out + 1] = detailLine(mode == "auction" and "Auction_StartPrice" or "Market_Price",
            getText(T .. "Paren", amountText(price) .. " " .. cur, range))
        out[#out + 1] = detailLine("Shop_AfterBalance",
            amountText(self:available() - listingFee(price, info.feePercent)) .. " " .. cur)
        if mode == "auction" then
            local hours = panel.auctionInfo or {}
            local minutes = self:minutesValue()
            out[#out + 1] = detailLine("Auction_Duration",
                getText(T .. "Paren", minutes and durationLabel(minutes) or "-",
                    getText(T .. "Auction_HoursHint", tostring(hours.minHours or 0), tostring(hours.maxHours or 0))))
            out[#out + 1] = detailLine("Market_Fee", amountText(listingFee(price, info.feePercent)) .. " " .. cur)
        else
            out[#out + 1] = detailLine("Market_Fee", amountText(listingFee(price, info.feePercent)) .. " " .. cur)
            out[#out + 1] = detailLine("Market_YouGet",
                amountText(price - ceilPercent(price, info.taxPercent)) .. " " .. cur)
        end
    end
    return out
end

-- Cheap guard first: while none of the five values the summary names has moved, prerender does
-- no work at all. layoutInside writes the summary itself, so a fresh row, candidate or snapshot
-- is always on the box before this ever runs.
function MarketDialog:syncSummary()
    if self.mode == "pick" then return end
    if not summaryMoved(self, self:priceValue(), self:qtyValue(), self:available(),
        self.message, self:minutesValue()) and self.sumCur == self:activeCurrency() then return end
    self.sumCur = self:activeCurrency()
    setSummary(self, self:summaryLines())
end

function MarketDialog:layoutInside(maxW, maxH)
    local mode = self.mode
    local pick = mode == "pick"
    local priceField = mode == "price" or mode == "auction" or mode == "bid"
    local multi = (mode == "price" or mode == "auction") and self:lotCount() > 1
    local chips = mode == "auction"
    -- only the seller's own steps offer a currency: a buyer trades the record's own
    local curChips = mode == "price" or mode == "auction"
    -- A market lot is a fixed size, so the room it needs is estimated once, when the step opens:
    -- what it costs to walk the container does not belong in a layout that runs on every resize.
    -- The server re-checks the room before it debits and asks again when it changed.
    if mode == "buy" and self.preview == nil then
        self.preview = C.deliveryPreview(self.row.item, self.row.qty, self.row.weight)
    end
    self.priceEntry:setVisible(priceField)
    self.qtyEntry:setVisible(multi)
    for _, b in ipairs(self.hourButtons) do b:setVisible(chips and b.internal ~= nil) end
    self.minutesEntry:setVisible(chips)
    for _, b in ipairs(self.currencyButtons) do b:setVisible(curChips) end
    self.pickList:setVisible(pick)
    self.onlyButton:setVisible(pick)
    -- the filter is for new requests (open only); the way to the board stays for a player who
    -- took part in one after requests stopped (C.listingVisible)
    local filter = pick and C.listingOpen()
    local asks = pick and C.listingVisible()
    self.requestButton:setVisible(filter)
    self.boardButton:setVisible(asks)
    if asks then
        local unread = math.floor(tonumber(C.listingInfo.unread) or 0)
        local board = unread > 0 and getText(T .. "Request_EntryUnread", tostring(unread)) or getText(T .. "Request_ViewAll")
        if self.boardButton.fullTitle ~= board then
            self.boardButton.fullTitle = board
            self.boardButton:setWidth(textWidth(board) + 22)
            U.setButtonTitle(self.boardButton, board)
        end
    end
    self.summaryBox:setVisible(not pick)
    local label = confirmLabel(mode)
    self.confirmButton:setVisible(label ~= nil)
    if label then
        -- fullTitle with it: Button:prerender offers a differing fullTitle as the hover tooltip and
        -- the focus ring captions it, so a stale one names the step this button was built for
        if self.confirmButton.title ~= label then
            self.confirmButton:setTitle(label)
            self.confirmButton.fullTitle = label
        end
        -- withdrawing a listing or an auction is the danger button, as on its row and its card
        self.confirmButton.style = (mode == "cancel" or mode == "acancel") and "danger" or "primary"
        self.confirmButton:setWidth(math.max(120, textWidth(label, UIFont.Medium) + 40))
    end
    local close = closeLabel(mode)
    if self.cancelButton.title ~= close then
        self.cancelButton:setTitle(close)
        self.cancelButton.fullTitle = close
        self.cancelButton:setWidth(textWidth(close) + 30)
    end
    local chipsX = PAD + textWidth(getText(T .. "Auction_Duration")) + PAD
    local curX = PAD + textWidth(getText(T .. "Trade_Currency")) + PAD
    local w
    if pick then
        -- the grid is the page: 90% of the content area, never under a readable minimum
        w = math.min(maxW, math.max(640, math.floor(maxW * 0.9)))
    elseif chips then
        -- wide enough for the duration chips on one line while the window allows it
        local want = chipsX + PAD
        for _, b in ipairs(self.hourButtons) do
            if b.internal then want = want + b.width + 6 end
        end
        w = math.max(360, math.min(maxW, want))
    else
        w = math.max(360, math.min(maxW, 520))
    end
    local footerW = self.cancelButton.width + PAD * 2
    if label then footerW = footerW + self.confirmButton.width + 8 end
    if asks then footerW = footerW + self.boardButton.width + 8 end
    w = math.min(maxW, math.max(w, footerW))
    local line = fontH.small + 8
    local buttonH = self.cancelButton.height
    local y = PAD
    if pick then
        -- title, the listable counter and the filter chip share the top line
        local chipH = self.onlyButton.height
        self.curY = nil
        local headH = math.max(fontH.medium, chipH)
        self.onlyButton:setX(w - PAD - self.onlyButton.width)
        self.onlyButton:setY(y + math.floor((headH - chipH) / 2))
        self.countR = self.onlyButton.x - 8
        if filter then
            self.requestButton:setX(self.onlyButton.x - 6 - self.requestButton.width)
            self.requestButton:setY(self.onlyButton.y)
            self.countR = self.requestButton.x - 8
        end
        self.titleY = y + math.floor((headH - fontH.medium) / 2)
        y = y + headH + PAD
        local tw, th = tileSize()
        local listW = w - PAD * 2
        -- the tail (status line, error line, buttons) is taken off the grid, so the dialog lands
        -- on the height the window gave it instead of growing past it
        local tail = PAD + line + line + 6 + buttonH + PAD
        local listH = math.max(60, maxH - y - tail)
        self.pickList:setX(PAD); self.pickList:setY(y)
        if self.pickList.width ~= listW or self.pickList.height ~= listH then
            self.pickList:resize(listW, listH)
        end
        local cols = self.pickList.cols
        cols.tileW, cols.tileH = tw, th
        -- the scrollbar (10 wide + 2 margin) appears as soon as the grid overflows: budget for
        -- it always, so the strips never have to reflow when it does
        local perRow = math.max(1, math.floor((listW - 12) / tw))
        if self.gridCols ~= perRow then
            self.gridCols = perRow
            self:rebuildGrid()
        end
        y = y + listH + PAD
        self.statusY = y; y = y + line
        -- the error line is always reserved: an answer from the server must not make the dialog
        -- (and with it the button under the cursor) jump
        self.messageY = y; y = y + line + 6
    else
        self.headY = y
        self.headH = math.max(ITEM_ICON, fontH.medium)
        self.titleY = y + math.floor((self.headH - fontH.medium) / 2)
        y = y + self.headH + PAD
        local entryH = self.priceEntry.height
        local fieldW = math.max(120, textWidth("999,999,999") + 30)
        local fieldsH = ((multi and 1 or 0) + (priceField and 1 or 0)) * (entryH + 8)
        local curH = curChips and (chipsHeight(self.currencyButtons, curX, w - PAD) + 8) or 0
        local chipH = self.hourButtons[1].height
        local chipRows, chipsH = 0, 0
        if chips then
            -- the chips wrap inside the width above; measuring the wrap first is what keeps the
            -- reader (and with it the dialog) inside the band
            local cx = chipsX
            chipRows = 1
            for _, b in ipairs(self.hourButtons) do
                if b.internal then
                    if cx > PAD and cx + b.width > w - PAD then cx = PAD; chipRows = chipRows + 1 end
                    cx = cx + b.width + 6
                end
            end
            chipsH = chipRows * chipH + (chipRows - 1) * 4 + 8 + entryH + 8
        end
        -- the price reference: the seller's own steps only, up to two lines, one always reserved
        -- so the answer landing moves nothing but a second line
        self.refLines, self.refY = nil, nil
        local refH = 0
        if curChips then
            self:wantPriceRef(self.cand and self.cand.item)
            self.refLines = U.wrapText(self:priceRefText() or "", w - PAD * 2, 2)
            refH = math.max(1, #self.refLines) * (fontH.small + 2) + 6
        end
        -- the reader takes what the fixed rows leave, and never more than its own text needs
        local lines = self:summaryLines()
        local boxW = w - PAD * 2
        local room = maxH - y - (PAD + fieldsH + refH + curH + chipsH + buttonH + PAD)
        local box = self.summaryBox
        box:setX(PAD); box:setY(y); box:setWidth(boxW)
        box:setHeight(math.max(fontH.small + 12, math.min(readerHeight(lines, boxW), room)))
        setSummary(self, lines)
        y = y + box.height + PAD
        self.qtyY, self.priceY, self.hoursY, self.minutesY, self.curY = nil, nil, nil, nil, nil
        if multi then
            self.qtyY = y
            self.qtyLabelW = placeField(self.qtyEntry, w, y, fieldW)
            y = y + entryH + 8
        end
        if priceField then
            self.priceY = y
            self.priceLabelW = placeField(self.priceEntry, w, y, fieldW)
            y = y + entryH + 8
        end
        if curChips then
            self.refY = y
            y = y + refH
            self.curY = y
            self.curLabelW = curX - PAD * 2
            y = placeChips(self.currencyButtons, curX, y, w - PAD, 8)
        end
        if chips then
            self.hoursY = y
            self.hoursLabelW = chipsX - PAD * 2
            local cx, cy = chipsX, y
            for _, b in ipairs(self.hourButtons) do
                if b.internal then
                    if cx > PAD and cx + b.width > w - PAD then cx = PAD; cy = cy + chipH + 4 end
                    b:setX(cx); b:setY(cy)
                    cx = cx + b.width + 6
                end
            end
            y = cy + chipH + 8
            self.minutesY = y
            self.minutesLabelW = placeField(self.minutesEntry, w, y, fieldW)
            y = y + entryH + 8
        end
    end
    self.buttonY = y
    self:setWidth(w)
    self:setHeight(y + buttonH + PAD)
    if label then
        self.confirmButton:setX(w - PAD - self.confirmButton.width)
        self.confirmButton:setY(self.buttonY)
        self.cancelButton:setX(self.confirmButton.x - 8 - self.cancelButton.width)
    else
        self.cancelButton:setX(w - PAD - self.cancelButton.width)
    end
    self.cancelButton:setY(self.buttonY)
    if asks then
        self.boardButton:setX(self.cancelButton.x - 8 - self.boardButton.width)
        self.boardButton:setY(self.buttonY)
    end
    self:syncSummary()      -- the text is already written: this only primes the change guard
end

function MarketDialog:prerender()
    local w, h = self.width, self.height
    local mode = self.mode
    local panel = self.panel
    local busy = panel.marketPending ~= nil
    fill(self, 0, 0, w, h, "surface")
    border(self, 0, 0, w, h, "accent")
    if mode == "pick" then
        local info = panel.marketInfo or {}
        -- title, counter and filter chip share the head line: the counter takes its width first
        self.countText = getText(T .. "Market_PickCount", tostring(self.candListable or 0),
            tostring(self.candTotal or 0))
        if info.mailCapacity then
            -- a listing takes a mailbox slot: the counter says how many are left
            self.countText = getText(T .. "Market_MailUsage", tostring(info.mailUsed or 0), tostring(info.mailCapacity))
                .. "   " .. self.countText
        end
        text(self, fitText(getText(T .. "Market_ListTitle"),
            self.countR - PAD - textWidth(self.countText) - PAD, UIFont.Medium), PAD, self.titleY, "text", UIFont.Medium)
        textRight(self, self.countText, self.countR,
            self.titleY + math.floor((fontH.medium - fontH.small) / 2), "textMuted")
        -- one pass over the grid: the tile under the cursor decides the status line, and the
        -- strips read the same two numbers back when they paint their hover highlight
        local list = self.pickList
        local hover = nil
        list.hoverIndex, list.hoverCol = nil, nil
        if list:isMouseOver() then
            local e, index, col = W.tileAt(list, list:getMouseX(), list:getMouseY())
            if e then
                hover, list.hoverIndex, list.hoverCol = e, index, col
            end
        end
        if not hover and Keys.isKeyboardFocused(list) then hover = gridCandidate(list) end
        -- an item dragged or sent here and still on its way, else the hovered tile, else the
        -- refusal of the last unlistable tile the player clicked, else the invitation to pick one
        local status, token = getText(T .. "Market_PickSelect"), "textMuted"
        if info.mailCapacity and (info.mailUsed or 0) >= info.mailCapacity then
            status, token = getText(T .. "Market_Error_mailbox_full"), "errorText"
        elseif self.want then
            status, token = getText(T .. (self.want.moving and "Drop_Moving" or "Drop_Reading")), "accent"
        elseif hover then
            status = hover.detailText
            if W.requestRow(hover) then
                -- a blocked item a request answers for: the click opens it, the line says so
                status, token = getText(T .. "Request_Join", hover.requestTag,
                    hover.detailText), "accent"
            elseif not hover.ok then token = "warn" end
        elseif self.pickNote then
            status, token = self.pickNote, "warn"
        end
        local statusW = w - PAD * 2
        if self.message then
            text(self, fitText(status, statusW), PAD, self.statusY, token)
        else
            -- the error line is free: a long status (a refusal and what to do about it) runs on
            -- into it instead of being cut after the first line
            local first, second = statusLines(status, statusW)
            text(self, first, PAD, self.statusY, token)
            if second then text(self, second, PAD, self.messageY, token) end
        end
        if (self.candTotal or 0) == 0 then
            -- an empty top level is not an empty character: where the rest is, and that it can
            -- be dragged in, on up to two lines
            for i, line in ipairs(U.wrapText(getText(T .. "Market_PickEmpty"), list.width - PAD * 3, 2)) do
                text(self, line, PAD * 2, list.y + 6 + (i - 1) * (fontH.small + 4), "textMuted")
            end
        elseif (self.candShown or 0) == 0 then
            text(self, getText(T .. "Market_NoMatch"), PAD * 2, list.y + 6, "textMuted")
        end
        -- the one place the picker says items can be dragged in, kept beside the buttons
        local hintR = self.boardButton:getIsVisible() and self.boardButton.x or self.cancelButton.x
        text(self, fitText(getText(T .. "Drop_PickHint"), hintR - PAD * 2), PAD,
            self.buttonY + math.floor((self.cancelButton.height - fontH.small) / 2), "textMuted")
        -- one line here: a several-paragraph refusal is joined, never painted over the buttons
        if self.message then text(self, fitText((string.gsub(self.message, "%s*\n%s*", " ")), w - PAD * 2), PAD, self.messageY, "errorText") end
        return
    end
    -- Every other step is the same shape: the icon and the title, the reader that spells out
    -- every value of the trade (including the server's refusal), and the fields this step needs.
    -- Nothing but the title and the field labels is painted here, so no amount can be cut by the
    -- room the window has left.
    local row, cand = self.row, self.cand
    drawIcon(self, (row and row.texture) or (cand and cand.texture), PAD,
        self.headY + math.floor((self.headH - ITEM_ICON) / 2), ITEM_ICON)
    local tx = PAD + ITEM_ICON + PAD
    local title = getText(T .. "Market_ListTitle")
    if mode == "buy" then title = getText(T .. "Market_BuyTitle", row.lotName)
    elseif mode == "cancel" then title = getText(T .. "Market_Cancel")
    elseif mode == "bid" then title = getText(T .. "Auction_BidTitle", row.nameText)
    elseif mode == "auction" then title = getText(T .. "Auction_CreateTitle")
    elseif mode == "acancel" then title = getText(T .. "Auction_CancelTitle") end
    text(self, fitText(title, w - tx - PAD, UIFont.Medium), tx, self.titleY, "text", UIFont.Medium)
    if self.qtyY then
        text(self, fitText(getText(T .. "Market_Qty"), self.qtyLabelW), PAD,
            self.qtyY + math.floor((self.qtyEntry.height - fontH.small) / 2), "textMuted")
    end
    if self.priceY then
        local key = "Market_Price"
        if mode == "bid" then key = "Auction_YourBid"
        elseif mode == "auction" then key = "Auction_StartPrice" end
        text(self, fitText(getText(T .. key), self.priceLabelW), PAD,
            self.priceY + math.floor((self.priceEntry.height - fontH.small) / 2), "textMuted")
    end
    if self.refY then
        self:pumpPriceRef()
        local refLines = self.refLines
        for i = 1, #refLines do
            text(self, refLines[i], PAD, self.refY + (i - 1) * (fontH.small + 2), "textMuted")
        end
    end
    if self.curY then
        text(self, fitText(getText(T .. "Trade_Currency"), self.curLabelW), PAD,
            self.curY + math.floor((self.currencyButtons[1].height - fontH.small) / 2), "textMuted")
    end
    if self.hoursY then
        text(self, fitText(getText(T .. "Auction_Duration"), self.hoursLabelW), PAD,
            self.hoursY + math.floor((self.hourButtons[1].height - fontH.small) / 2), "textMuted")
    end
    if self.minutesY then
        text(self, fitText(getText(T .. "Auction_CustomMinutes"), self.minutesLabelW), PAD,
            self.minutesY + math.floor((self.minutesEntry.height - fontH.small) / 2), "textMuted")
    end
    self:syncSummary()
    local price = self:priceValue() or 0
    -- A step that spends or receives has to know its currency: a record without one is refused
    -- here rather than sent with a currency this client picked for it. Pulling an own listing
    -- or auction back moves no money at all -- the server hands the items over and settles
    -- nothing -- so a record whose currency it could not prove may still be withdrawn.
    local moneyless = mode == "cancel" or mode == "acancel"
    local ok = moneyless or self:activeCurrency() ~= nil
    if mode == "buy" then ok = ok and self:available() - row.price >= 0
    elseif mode == "bid" then
        ok = ok and price >= row.minNext and not row.ended and self:available() - self:bidReserve(price) >= 0
    elseif mode == "auction" then ok = ok and price > 0 and self:qtyValue() ~= nil and self:minutesValue() ~= nil
    elseif mode == "price" then ok = ok and price > 0 and self:qtyValue() ~= nil end
    for _, b in ipairs(self.currencyButtons) do b:setEnable(not busy) end
    self.confirmButton:setEnable(ok and not busy and panel:tradeAllowed())
end

function MarketDialog:render() end

function MarketDialog:onMouseDown() return true end
function MarketDialog:onMouseUp() return true end
function MarketDialog:onMouseMove() return true end

-- ---------- transfer dialog ----------
-- Player-to-player transfer (design player-transfer.md section 4), the BuyDialog shape in two
-- steps. Fill: the recipient (candidates over transfer.recipients: online players and recent
-- counterparties; an offline account is typed in full and matched exactly by the server), the
-- currency, the amount, an optional memo, and a live preview of what it costs. Confirm: every
-- value spelled out -- the whole account name included, whatever its length -- and a primary
-- button that states the consequence. The server re-checks everything; the client only asks.
local TransferDialog = ISPanel:derive("MinidoracatEconomyTransferDialog")
local MEMO_MAX = 64
local READ_GAP_MS = 650       -- the server drops a second command inside 500 ms, and never answers it
local READ_TIMEOUT_MS = 8000
-- The field a refusal is shown next to; every other code is about the request as a whole.
local TRANSFER_ERROR_FIELDS = { unknown_recipient = "to", self_transfer = "to", recipient_frozen = "to",
    recipient_cap = "amount", amount_range = "amount", daily_limit = "amount",
    insufficient_funds = "amount", currency_not_transferable = "currency", request_too_long = "memo" }

-- The wallet's transfer button: nil when the feature is off or no currency may be sent (the
-- button is not there at all), else false when it is open or the reason it is shut. A mirror of
-- the server's own gates for the button's sake; the server checks them all again.
function D.transferGate()
    if C.option("TransferEnabled") ~= true then return nil end
    local any = false
    for _, cur in ipairs(C.currencies or {}) do
        if cur.directTransfer == true and cur.enabled ~= false then any = true end
    end
    if not any then return nil end
    if C.wallet and C.wallet.frozen then return getText(T .. "Transfer_Error_account_frozen") end
    if C.option("TransferRemote") ~= true and not C.nearTerminal() then
        -- read every frame (Panel:syncTransfer): no reply-shaped table, and withHint is cached
        local s = getText(T .. "Transfer_Error_not_at_terminal")
        return C.Navigate and C.Navigate.withHint(s) or s
    end
    return false
end

-- One refusal, worded with its way out. `args` is the server's reply, or a local check shaped
-- like one; `currency` names the money when the reply does not.
function D.transferError(args, currency)
    local code = tostring(args.error or "")
    if code == "forbidden" then return getText(T .. "Ent_Error_forbidden") end
    local cur = args.currency or currency
    if code == "insufficient_funds" then
        return getText(T .. "Transfer_Error_insufficient_funds", moneyText(args.needed, cur))
    elseif code == "daily_limit" then
        return getText(T .. "Transfer_Error_daily_limit", amountOrDash(args.remainingToday))
    elseif code == "fee_changed" then
        return getText(T .. "Transfer_Error_fee_changed", moneyText(args.feeNow, cur))
    elseif code == "amount_range" then
        return getText(T .. "Transfer_Error_amount_range", amountOrDash(args.min), amountOrDash(args.max))
    elseif code == "account_too_new" then
        return getText(T .. "Transfer_Error_account_too_new", amountOrDash(C.option("TransferMinAccountDays")),
            U.stampText(tonumber(args.availableAt), U.localOffsetMinutes()))
    end
    local s = getTextOrNull(T .. "Transfer_Error_" .. code)
    -- away from every terminal: the way to the nearest one goes with it (ECNavigate)
    if s and code == "not_at_terminal" and C.Navigate then return C.Navigate.withHint(s) end
    if s then return s end
    U.logUnknown("transfer error", code)
    return getText(T .. "Transfer_Error_other")
end

function TransferDialog:createChildren()
    local bh = math.max(28, fontH.medium + 10)
    local nextLabel = getText(T .. "Transfer_Next")
    self.confirmButton = Button.create(0, 0, math.max(120, textWidth(nextLabel, UIFont.Medium) + 40), bh,
        nextLabel, self, TransferDialog.onConfirm, "primary")
    self.confirmButton.font = UIFont.Medium
    self:addChild(self.confirmButton)
    local cancel = getText(T .. "Admin_Cancel")
    self.cancelButton = Button.create(0, 0, textWidth(cancel) + 30, bh, cancel, self, TransferDialog.onCancel, "chip")
    self:addChild(self.cancelButton)
    self.currencyButtons = newCurrencyChips(self, TransferDialog.onCurrency)
    local eh = math.max(26, fontH.small + 12)
    self.amountEntry = newEntry(140, eh, nil, true)
    self:addChild(self.amountEntry)
    self.memoEntry = U.newEntry(200, eh, { maxLen = MEMO_MAX, clear = true,
        placeholder = getText(T .. "Transfer_MemoHint") })
    self:addChild(self.memoEntry)
    -- every value of the transfer, scrolling: at the largest UI font there is no room to stack
    -- them as lines, and none of them -- the full account name least of all -- may be cut
    self.summaryBox = newReader(self, 240, fontH.small * 2 + 12)
    -- last, so its candidate list drops over every field under the box
    self.picker = C.PlayerPicker.create(self, function(_, args) return self:sendRecipients(args) end,
        function() return self.recipientsAt ~= nil end, C.newRequestId,
        function() end, "transfer", "transfer.recipients")
    self.picker:setVisible(true)
end

-- The window opened the dialog: the currency starts on the first one that may be sent, and the
-- limits, the fee and the day's allowance are asked for.
function TransferDialog:open()
    self.step = "fill"
    self:syncCurrency()
    self.infoWanted = true
end

function TransferDialog:transferable(id)
    local cur = C.currency(id)
    if not (cur and cur.directTransfer == true and cur.enabled ~= false) then return false end
    local list = self.info and self.info.currencies
    if type(list) ~= "table" then return true end
    for _, v in ipairs(list) do
        if v == id then return true end
    end
    return false
end

-- Keep the chosen currency while it may still be sent, else move to the first one that may.
function TransferDialog:syncCurrency()
    if self.currency == nil or not self:transferable(self.currency) then
        self.currency = nil
        for _, b in ipairs(self.currencyButtons) do
            if self.currency == nil and self:transferable(b.internal) then self.currency = b.internal end
        end
    end
    for _, b in ipairs(self.currencyButtons) do b.active = b.internal == self.currency end
end

function TransferDialog:onCurrency(button)
    if self.panel.transferPending ~= nil or self.currency == button.internal then return end
    self.currency = button.internal
    for _, b in ipairs(self.currencyButtons) do b.active = b.internal == self.currency end
end

function TransferDialog:onCancel() self.panel:closeTransfer() end

-- The candidate read: one in flight, and never inside the server's own command window (a
-- dropped command is never answered). false keeps the box's query armed for the next frame.
function TransferDialog:sendRecipients(args)
    local now = EC.now()
    if self.recipientsAt ~= nil or (self.recipientsDoneAt and now - self.recipientsDoneAt < READ_GAP_MS) then
        return false
    end
    self.recipientsAt, self.recipientsId = now, args.requestId
    C.requestTransferRecipients(args.query, args.requestId)
    return true
end

-- The two reads this dialog asked for; anything it did not ask for is left alone.
function TransferDialog:onRead(kind, args)
    if kind == "transfer.recipients" then
        if args.requestId == self.recipientsId then
            self.recipientsAt, self.recipientsId, self.recipientsDoneAt = nil, nil, EC.now()
        end
        self.picker:onReply(args)
        return
    end
    if args.requestId == nil or args.requestId ~= self.infoId then return end
    self.infoId, self.infoAt, self.infoDoneAt = nil, nil, EC.now()
    if args.ok == false then
        self.infoError = args.error or "other"
    else
        self.info, self.infoError = args, nil
        self:syncCurrency()
    end
    self.panel:layoutDialog(self)
end

-- Reads are safe to repeat: a lost transfer.info is simply asked again, paced like every read
-- (one in flight, the next READ_GAP_MS after the previous answer or timeout, not its send).
function TransferDialog:pumpReads()
    local now = EC.now()
    if self.infoId ~= nil and now - self.infoAt > READ_TIMEOUT_MS then
        self.infoId, self.infoAt, self.infoWanted, self.infoError, self.infoDoneAt = nil, nil, true, "timeout", now
    end
    if self.infoWanted and self.infoId == nil and now - (self.infoDoneAt or 0) >= READ_GAP_MS then
        self.infoWanted = nil
        self.infoId, self.infoAt = C.newRequestId(), now
        C.requestTransferInfo(self.infoId)
    end
    if self.recipientsAt ~= nil and now - self.recipientsAt > READ_TIMEOUT_MS then
        self.recipientsAt, self.recipientsId, self.recipientsDoneAt = nil, nil, now
        self.picker:onTimeout()
    end
end

function TransferDialog:recipient() return self.picker:getText() end

-- Whole numbers only: the entry filters the keyboard, this filters a paste.
function TransferDialog:amountValue()
    local raw = string.match(entryText(self.amountEntry), "^%s*(.-)%s*$")
    if not string.match(raw, "^%d+$") then return nil end
    local n = tonumber(raw)
    if not n or n <= 0 then return nil end
    return math.floor(n)
end

function TransferDialog:memo()
    local m = string.match(entryText(self.memoEntry), "^%s*(.-)%s*$")
    return m ~= "" and m or nil
end

-- The server's own fee for this very amount once it has named one (fee_changed), else the
-- percentage it last stated, rounded up the way the server rounds (at least 1 when it is on).
function TransferDialog:fee(amount)
    if amount == nil then return nil end
    local q = self.feeQuote
    if q and q.amount == amount and q.currency == self.currency and q.fee then return q.fee end
    local p = tonumber(self.info and self.info.feePercent) or tonumber(C.option("TransferFeePercent"))
    if p == nil then return nil end
    return ceilPercent(amount, p)
end

function TransferDialog:available()
    local bal = self.currency and C.wallet and C.wallet.balances and C.wallet.balances[self.currency]
    return bal and tonumber(bal.available) or 0
end

-- The account-age gate: the moment it opens, or nil when it is open already.
function TransferDialog:readyAt()
    local at = tonumber(self.info and self.info.readyAt)
    if at and at > EC.now() then return at end
    return nil
end

-- The checks the client can make before anything goes out: field, text -- or nil when none fails.
function TransferDialog:check()
    local info = self.info
    if info == nil then return "general", getText(T .. "Transfer_Loading") end
    local ready = self:readyAt()
    if ready then return "general", D.transferError({ error = "account_too_new", availableAt = ready }) end
    local to = self:recipient()
    if to == "" then return "to", getText(T .. "Transfer_Error_no_recipient") end
    if C.isMe(to) then return "to", D.transferError({ error = "self_transfer" }) end
    if self.currency == nil then return "currency", D.transferError({ error = "currency_not_transferable" }) end
    local amount = self:amountValue()
    local min, max = tonumber(info.min) or 1, tonumber(info.maxPerTx)
    if amount == nil or amount < min or (max ~= nil and amount > max) then
        return "amount", D.transferError({ error = "amount_range", min = min, max = max })
    end
    local left = tonumber(info.remainingToday)
    if left ~= nil and amount > left then
        return "amount", D.transferError({ error = "daily_limit", remainingToday = left })
    end
    local short = amount + (self:fee(amount) or 0) - self:available()
    if short > 0 then
        return "amount", D.transferError({ error = "insufficient_funds", needed = short }, self.currency)
    end
    return nil
end

function TransferDialog:setError(field, text)
    self.fieldError = field and { field = field, text = text } or nil
    self.panel:layoutDialog(self)
end

-- One button, two meanings: on the fill step it checks and moves on, on the confirm step it
-- sends. Enter on it therefore only ever sends from the confirm step.
function TransferDialog:onConfirm()
    if self.panel.transferPending ~= nil then return end
    local field, msg = self:check()
    local gate = D.transferGate()
    if gate then field, msg = "general", gate end
    if field then
        if field ~= "general" then self.step = "fill" end
        self:setError(field, msg)
        Keys.invalidate(self.panel)
        return
    end
    if self.step == "fill" then
        local keyboard = Keys.isKeyboardFocused(Keys.focused())
        self.step = "confirm"
        self.picker:close()
        self.picker:blur()
        self:setError(nil)
        Keys.invalidate(self.panel)
        Keys.focusControl(self.confirmButton, keyboard)
        return
    end
    self:submit()
end

function TransferDialog:submit()
    local to, amount, cur, memo = self:recipient(), self:amountValue(), self.currency, self:memo()
    local fee = self:fee(amount)
    local key = table.concat({ to, cur, tostring(amount), tostring(fee), memo or "" }, "\1")
    -- A press after a timeout carries the very request that timed out: the server answers a
    -- repeated id with the result it recorded (duplicate) instead of moving the money twice.
    -- Anything the player changed since is a new request with a new id.
    if not (self.sent and self.sent.key == key) then
        self.sent = { key = key, requestId = C.newRequestId() }
    end
    self:setError(nil)
    self.panel.transferPending = { requestId = self.sent.requestId, at = EC.now() }
    C.transfer(to, cur, amount, fee, memo, self.sent.requestId)
end

-- The server answered and refused: the next press is a new request. A fee that moved keeps the
-- confirm step (the new fee is on it, and one more press accepts it); a refusal that belongs to
-- a field goes back to that field. The limits behind the refusal are read again either way.
function TransferDialog:onRefused(args)
    self.sent = nil
    local code = tostring(args.error or "")
    local field = "general"
    if code == "fee_changed" then
        self.feeQuote = { amount = tonumber(args.amount) or self:amountValue(),
            currency = args.currency or self.currency, fee = tonumber(args.feeNow) }
    else
        field = TRANSFER_ERROR_FIELDS[code] or "general"
        if field ~= "general" then self.step = "fill" end
    end
    self.infoWanted = true
    self:setError(field, D.transferError(args, self.currency))
    Keys.invalidate(self.panel)
end

-- No answer: the write may or may not have landed, so nothing is resent on its own. The balance
-- and the day's allowance are read back; a press of the confirm carries the same requestId.
function TransferDialog:onTimeout()
    self.infoWanted = true
    C.requestWallet()
    self:setError("general", getText(T .. "Transfer_Error_timeout"))
end

-- Every value of the transfer, in reading order; the refusal (or the gate) comes first, because
-- the reader scrolls back to the top whenever its text changes.
function TransferDialog:summaryLines()
    local out = {}
    local err, info = self.fieldError, self.info
    if self.gateText then out[#out + 1] = self.gateText; out[#out + 1] = "" end
    if err and err.field == "general" then out[#out + 1] = err.text; out[#out + 1] = "" end
    if self.panel.transferPending ~= nil then out[#out + 1] = getText(T .. "Transfer_Sending"); out[#out + 1] = "" end
    if info == nil then
        local key = "Transfer_Loading"
        if self.infoError == "timeout" then key = "Transfer_InfoRetry" end
        out[#out + 1] = self.infoError and self.infoError ~= "timeout"
            and D.transferError({ error = self.infoError }) or getText(T .. key)
        return out
    end
    local ready = self:readyAt()
    if ready then out[#out + 1] = D.transferError({ error = "account_too_new", availableAt = ready }); out[#out + 1] = "" end
    local cur, amount = self.currency, self:amountValue()
    local fee = self:fee(amount)
    local total = amount and fee and (amount + fee) or nil
    local left = tonumber(info.remainingToday)
    if self.step == "confirm" then
        out[#out + 1] = detailLine("Transfer_Recipient", self:recipient())
        out[#out + 1] = detailLine("Trade_Currency", currencyLabel(cur))
        out[#out + 1] = detailLine("Transfer_Amount", moneyText(amount, cur))
    end
    -- before an amount is typed there is no fee or total yet: a plain dash, not "not provided"
    out[#out + 1] = getText(T .. "Transfer_FeeLine", tostring(info.feePercent or "-"), fee and moneyText(fee, cur) or "-")
    out[#out + 1] = detailLine("Transfer_Total", total and moneyText(total, cur) or "-")
    out[#out + 1] = detailLine("Shop_AfterBalance", moneyText(self:available() - (total or 0), cur))
    out[#out + 1] = detailLine("Transfer_RemainingToday", left == nil and getText(T .. "Transfer_Unlimited")
        or amountText(math.max(0, left - (amount or 0))))
    if self.step == "confirm" then
        out[#out + 1] = detailLine("Transfer_Memo", self:memo() or "-")
        out[#out + 1] = ""
        out[#out + 1] = getText(T .. "Transfer_Final")
    else
        out[#out + 1] = getText(T .. "Transfer_Range", amountOrDash(info.min), amountOrDash(info.maxPerTx))
    end
    return out
end

-- Cheap guard first: nothing is rebuilt while none of the values the reader names has moved.
function TransferDialog:syncSummary()
    local to, memo = self:recipient(), self:memo()
    local pending = self.panel.transferPending ~= nil
    if not summaryMoved(self, self:amountValue(), self:available(), self.fieldError, self.info, self.gateText)
        and self.sumCur == self.currency and self.sumTo == to and self.sumMemo == memo
        and self.sumPending == pending and self.sumStep == self.step and self.sumQuote == self.feeQuote
        and self.sumInfoError == self.infoError then return end
    self.sumCur, self.sumTo, self.sumMemo, self.sumPending = self.currency, to, memo, pending
    self.sumStep, self.sumQuote, self.sumInfoError = self.step, self.feeQuote, self.infoError
    setSummary(self, self:summaryLines())
end

-- A field the player edits drops the refusal shown next to it (the IME can change a box without
-- a callback, so the values are compared rather than waiting for one).
function TransferDialog:watchEdits()
    local to, amountRaw, memo = self:recipient(), entryText(self.amountEntry), entryText(self.memoEntry)
    if to == self.editTo and amountRaw == self.editAmount and memo == self.editMemo
        and self.currency == self.editCur then return end
    local err = self.fieldError
    local moved = (err ~= nil) and ((err.field == "to" and to ~= self.editTo)
        or (err.field == "amount" and amountRaw ~= self.editAmount)
        or (err.field == "memo" and memo ~= self.editMemo)
        or (err.field == "currency" and self.currency ~= self.editCur))
    self.editTo, self.editAmount, self.editMemo, self.editCur = to, amountRaw, memo, self.currency
    if moved then self:setError(nil) end
end

-- The refusal of `field`, wrapped, from `y` down. Returns the y below it.
function TransferDialog:placeError(field, y, w)
    local err = self.fieldError
    if not (err and err.field == field) then return y end
    self.errField, self.errY = field, y
    self.errLines = U.wrapText(err.text, w - PAD * 2, 3)
    return y + #self.errLines * (fontH.small + 2) + 4
end

-- One labelled row: the control on the right, the label in what is left (fitted when painted),
-- and the refusal of this field on the lines under it. The recipient's refusal goes above its
-- box instead: the candidate list opens under that box and would cover it. Returns the y below.
function TransferDialog:placeRow(field, y, h, w)
    self.rowY[field] = y
    y = y + h + 6
    if field == "to" then return y end
    return self:placeError(field, y, w)
end

function TransferDialog:layoutInside(maxW, maxH)
    local fillStep = self.step == "fill"
    local w = math.max(360, math.min(maxW, 560))
    local buttonH = self.cancelButton.height
    local y = PAD
    self.titleY = y
    y = y + fontH.medium + PAD
    self.rowY = {}
    self.errField, self.errY, self.errLines = nil, nil, nil
    self.picker:setVisible(fillStep)
    self.amountEntry:setVisible(fillStep)
    self.memoEntry:setVisible(fillStep)
    for _, b in ipairs(self.currencyButtons) do b:setVisible(fillStep and self:transferable(b.internal)) end
    local fieldW = math.max(160, math.floor((w - PAD * 3) * 0.62))
    local fieldX = w - PAD - fieldW
    self.labelW = fieldX - PAD * 2
    if fillStep then
        local entryH = self.picker.entry.height
        y = self:placeError("to", y, w)
        self.picker:layout(fieldX, y, fieldW, math.max(60, maxH - y - entryH - PAD))
        y = self:placeRow("to", y, entryH, w)
        local chipsH = math.max(self.currencyButtons[1] and self.currencyButtons[1].height or CHIP_H,
            chipsHeight(self.currencyButtons, fieldX, w - PAD))
        placeChips(self.currencyButtons, fieldX, y, w - PAD, 0)
        y = self:placeRow("currency", y, chipsH, w)
        for _, pair in ipairs({ { "amount", self.amountEntry }, { "memo", self.memoEntry } }) do
            local box = pair[2]
            box:setX(fieldX); box:setY(y); box:setWidth(fieldW)
            y = self:placeRow(pair[1], y, box.height, w)
        end
        self.rowH = { to = entryH, currency = chipsH, amount = self.amountEntry.height, memo = self.memoEntry.height }
    end
    -- the reader takes what the rows leave, and never more than its own text needs
    local lines = self:summaryLines()
    local boxW = w - PAD * 2
    local room = maxH - y - (PAD + buttonH + PAD)
    local box = self.summaryBox
    box:setX(PAD); box:setY(y); box:setWidth(boxW)
    box:setHeight(math.max(fontH.small + 12, math.min(readerHeight(lines, boxW), room)))
    setSummary(self, lines)
    y = y + box.height + PAD
    -- The primary button states the consequence on the confirm step: "Send <account> <total>
    -- <currency>". A name too long for the row is cut on the button -- the name, never the total
    -- and currency -- while fullTitle (the tooltip) and the reader above keep it whole.
    local room2 = w - PAD * 3 - self.cancelButton.width
    local label = getText(T .. "Transfer_Next")
    local shown = label
    if not fillStep then
        local amount = self:amountValue()
        local fee = self:fee(amount)
        local name = self:recipient()
        local total, unit = amountOrDash(amount and fee and (amount + fee) or nil), currencyLabel(self.currency)
        label = getText(T .. "Transfer_ConfirmButton", name, total, unit)
        shown = label
        local over = textWidth(label, UIFont.Medium) + 40 - room2
        if over > 0 then
            shown = getText(T .. "Transfer_ConfirmButton",
                fitText(name, textWidth(name, UIFont.Medium) - over, UIFont.Medium), total, unit)
        end
    end
    self.confirmButton:setWidth(math.max(120, math.min(room2, textWidth(shown, UIFont.Medium) + 40)))
    U.setButtonTitle(self.confirmButton, shown, UIFont.Medium)
    self.confirmButton.fullTitle = label
    self.buttonY = y
    self:setWidth(w)
    self:setHeight(y + buttonH + PAD)
    self.confirmButton:setX(w - PAD - self.confirmButton.width)
    self.confirmButton:setY(y)
    self.cancelButton:setX(self.confirmButton.x - 8 - self.cancelButton.width)
    self.cancelButton:setY(y)
    self:syncSummary()      -- the text is already written: this only primes the change guard
end

function TransferDialog:keyboardTargets()
    local out = {}
    if self.step == "fill" then
        for _, desc in ipairs(self.picker:keyboardTargets()) do out[#out + 1] = desc end
        out[#out + 1] = { kind = "group", controls = self.currencyButtons, label = getText(T .. "Trade_Currency") }
        out[#out + 1] = { kind = "entry", control = self.amountEntry._entry, frame = self.amountEntry,
            label = getText(T .. "Transfer_Amount") }
        out[#out + 1] = { kind = "entry", control = self.memoEntry._entry, frame = self.memoEntry,
            label = getText(T .. "Transfer_Memo") }
    end
    -- the reader holds every value of the transfer: the ring scrolls it, and never focuses it
    out[#out + 1] = { kind = "scroll", control = self.summaryBox, focusable = false, label = getText(T .. "Kb_Detail") }
    out[#out + 1] = { kind = "group", controls = { self.confirmButton, self.cancelButton },
        label = getText(T .. "Kb_Dialog_Actions") }
    return out
end

local TRANSFER_ROW_LABELS = { to = "Transfer_Recipient", currency = "Trade_Currency",
    amount = "Transfer_Amount", memo = "Transfer_Memo" }

function TransferDialog:prerender()
    local w, h = self.width, self.height
    self:pumpReads()
    fill(self, 0, 0, w, h, "surface")
    border(self, 0, 0, w, h, "accent")
    text(self, fitText(getText(T .. (self.step == "fill" and "Transfer_Title" or "Transfer_ConfirmTitle")),
        w - PAD * 2, UIFont.Medium), PAD, self.titleY, "text", UIFont.Medium)
    for field, rowY in pairs(self.rowY or {}) do
        text(self, fitText(getText(T .. TRANSFER_ROW_LABELS[field]), self.labelW), PAD,
            rowY + math.floor((self.rowH[field] - fontH.small) / 2), "textMuted")
    end
    if self.errY then
        for i, line in ipairs(self.errLines) do
            text(self, line, PAD, self.errY + (i - 1) * (fontH.small + 2), "errorText")
        end
    end
    self:watchEdits()
    -- the gate can close under an open dialog (the player walked off, an admin froze the account)
    local gate = D.transferGate()
    local gateText = gate or nil
    if gateText ~= self.gateText then
        self.gateText = gateText
        self.panel:layoutDialog(self)
    end
    self:syncSummary()
    local pending = self.panel.transferPending ~= nil
    for _, b in ipairs(self.currencyButtons) do b:setEnable(not pending) end
    self.confirmButton:setEnable(not pending and gate == false and self.info ~= nil and self:readyAt() == nil)
end

function TransferDialog:render() end

function TransferDialog:onMouseDown() return true end
function TransferDialog:onMouseUp() return true end
function TransferDialog:onMouseMove() return true end

D.BuyDialog = BuyDialog
D.MarketDialog = MarketDialog
D.TransferDialog = TransferDialog
D.AUCTION_MODES = AUCTION_MODES

return D
