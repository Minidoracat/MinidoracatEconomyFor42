-- MinidoracatEconomyFor42 - system shop: sell side (spec 12 stage C) and buyback (stage G).
--
-- The catalog is a server-owned file, MinidoracatEconomy/catalog.json (one JSON
-- document: {"items":[{"id","item","name"?,"qty","category","enabled","dailyCap","dailyCapScope",
-- "perPlayerCap"?,"restockSchedule"?,"buybackCap","buybackSchedule"?,
-- "prices":{"<currency>":{"price","bidPrice","enabled","buyback"}}}]}), read at
-- start, on admin.catalog{action="reload"} and by itself within about half a minute of a hand
-- edit (S.watchFile); a broken file keeps the previous catalog and the
-- error is shown in the panel. A SKU carries one quote per currency it trades in: `price` is
-- what a copy costs in that currency, `bidPrice` what buyback pays for it, `enabled` whether it
-- sells in that currency and `buyback` whether it is bought back in it. A currency with no quote
-- is not on offer at all - it is never a free one and never silently swapped for another. Rows
-- written before the shop had more than one currency carry a flat price and are normalised into
-- prices.survivor once, on the way in; the writer only ever writes the current shape.
-- The admin page edits the per-SKU numbers and flags, appends rows and removes them; every edit
-- is written straight back into the file (the file is the single source of truth, it never
-- rolls back with the world save; a hand edit not taken in yet is detected by hash and the
-- panel's write refused until it is). Every change is pushed to everyone online. Players see the
-- catalog under a revision string (the file hash); shop.buy and shop.sell carry that revision
-- and are refused when the catalog changed underneath (no silent repricing). A row taken off
-- the shelf (enabled = false) only stops selling: its buyback quotes stay in force until they
-- are switched off or the row is removed.
-- `name` is optional: the name a bought copy carries (a fresh item whose only change is that name,
-- Codec.rebuild `fresh`), and the one name besides none that buyback still takes as new for this
-- row (Codec.isCanonical allowName). A row without it sends the item under its own name. An item
-- with a fluid container cannot show a name (EC.hidesItemName), so a name on one is refused
-- (name_not_shown) - at load like any other bad row, and on every panel write.
--
-- A purchase names its currency, burns it (player -> SYSTEM_BURN), counts against the SKU's
-- cap: dailyCapScope "player"/"global" use the reward day (ECRewards.dayKey), while
-- "lifetime" counts all this account's purchases since tracking began in this world.
-- The published dailyCap field still holds the limit in shares; 0 means unlimited.
-- The letter is built and weighed before the debit: an item this server cannot create
-- costs nothing, and a purchase that does not fit in the backpack is refused with
-- mail_confirmation_required (nothing debited, no entry) until the client confirms the mailbox.
--
-- Buyback is the faucet: the player hands over canonical copies of a SKU (Codec.isCanonical) and
-- the server mints the chosen currency's bidPrice per unit (SYSTEM_MINT -> player), destroying
-- the items in the same tick through the mailbox's three-phase list-out (M.beginOut /
-- M.abortOut / M.finishOut, pending kind "buyback": a crash between the removal and the credit
-- is repaired by ECMailbox.reconcileOuts, rows 4-6). Three gross mint caps per reward day, none
-- reopened by burns: per SKU (shares available so far, one pool across currencies), and per
-- account and server-wide (coins, per currency, ECConfig buybackCaps). A currency whose account
-- or server cap is 0 does not buy back at all; the sandbox ShopBuybackEnabled switch closes the
-- faucet for every currency at once. ECCodec and ECMarket load after this file (they require
-- it), so they are reached through S at call time.

if not MinidoracatEconomy or not MinidoracatEconomy.Mailbox then
    require "MinidoracatEconomy/ECMailbox"
end
local EC = MinidoracatEconomy
if EC and not EC.BuybackSchedule then require "MinidoracatEconomy/ECBuybackSchedule" end
local B = EC and EC.BuybackSchedule
local S = EC and EC.Server
local L = EC and EC.Ledger
local X = EC and EC.Export
local Cfg = EC and EC.Config
local R = EC and EC.Rewards
local T = EC and EC.Terminal
local M = EC and EC.Mailbox
if not S or not S.AUTHORITY or not L or not X or not Cfg or not R or not T or not M then
    return
end

EC.Shop = EC.Shop or {}
local Shop = EC.Shop

Shop.FILE = X.ROOT .. "/catalog.json"
Shop.SEED_FILE = X.ROOT .. "/buyback-seed.txt"
Shop.FILE_ACTOR = "catalog.json"   -- who the audit names when the server took a hand edit in by itself
Shop.BURN_ACCOUNT = "SYSTEM_BURN"
Shop.MINT_ACCOUNT = "SYSTEM_MINT"
-- The hard ceiling on the catalog's size, and the top of the ShopMaxItems option (ECCore: one
-- number). Every reply that carries the catalog (shop.list, admin.catalog) holds every row, and
-- one reply must stay under S.REPLY_MAX_BYTES. Only a single number per row and direction stands
-- for the next release. The editor can request one row's schedules, never all of them (SD-12).
-- A longer NAME_MAX has to be paid for here first. The host's own limit is
-- ShopMaxItems (Shop.maxItems): a catalog change is pushed whole to every online player, so a
-- bigger shop costs that much more on every edit. A file over the hard ceiling is refused at load;
-- the option only ever refuses an add.
Shop.MAX_SKUS = EC.OPTION_BY_KEY.ShopMaxItems.max
Shop.ID_MAX = 32
Shop.CATEGORY_MAX = 32
Shop.NAME_MAX = 48            -- characters (Kahlua's #); the wire budget above counts them as 3 bytes
Shop.QTY_MAX = 50
-- Shares per order: the host's ShopMaxPerOrder (Shop.countMax); the top of that option is the hard
-- ceiling a request is shaped against. An order never carries more than ITEMS_PER_BUY_MAX items
-- whatever its shares (20 nails a share allow 5), and a share is at least one item, so the option
-- stops at that number (ECCore: one number).
Shop.COUNT_MAX = EC.OPTION_BY_KEY.ShopMaxPerOrder.max
Shop.ITEMS_PER_BUY_MAX = 100
Shop.PRICE_MAX = 1000000000
Shop.CAP_MAX = 1000000
Shop.DAILY_KEEP_DAYS = 31
Shop.FILE_LINES_MAX = 20000
Shop.BUYBACK_DAY_VERSION = 2
-- Fields of a SKU an admin patch may change on an existing row. id and item are fixed once the
-- row exists; the per-currency numbers live under `prices` and are patched leaf by leaf. An empty
-- name clears it.
Shop.UPDATE_FIELDS = { "qty", "category", "name", "dailyCap", "dailyCapScope", "perPlayerCap", "restockSchedule",
    "enabled", "buybackCap", "buybackSchedule" }
Shop.QUOTE_FIELDS = { "price", "bidPrice", "enabled", "buyback" }

-- Written when the file is missing so the host sees the shape. Prices are in the survivor
-- currency (daily check-in pays 30 by default); the host is expected to edit this and to add
-- the quotes of any other currency it wants the shop to trade in. bidPrice is what buyback would
-- pay once the host turns that quote's buyback flag (and the sandbox switch) on.
Shop.DEFAULT_ITEMS = {
    { id = "bandage", item = "Base.Bandage", qty = 1, dailyCap = 5, category = "medical",
        prices = { survivor = { price = 12, bidPrice = 5 } } },
    { id = "antibiotics", item = "Base.Antibiotics", qty = 1, dailyCap = 2, dailyCapScope = "global", category = "medical",
        prices = { survivor = { price = 60, bidPrice = 25 } } },
    { id = "ripped_sheets", item = "Base.RippedSheets", qty = 5, dailyCap = 5, category = "medical",
        prices = { survivor = { price = 10, bidPrice = 4 } } },
    { id = "canned_corn", item = "Base.CannedCorn", qty = 2, dailyCap = 5, category = "food",
        prices = { survivor = { price = 20, bidPrice = 8 } } },
    { id = "nails", item = "Base.Nails", qty = 20, dailyCap = 5, category = "material",
        prices = { survivor = { price = 25, bidPrice = 10 } } },
    { id = "screws", item = "Base.Screws", qty = 20, dailyCap = 5, category = "material",
        prices = { survivor = { price = 25, bidPrice = 10 } } },
    { id = "plank", item = "Base.Plank", qty = 5, dailyCap = 5, category = "material",
        prices = { survivor = { price = 30, bidPrice = 12 } } },
    { id = "rope", item = "Base.Rope", qty = 2, dailyCap = 5, category = "material",
        prices = { survivor = { price = 24, bidPrice = 10 } } },
    { id = "twine", item = "Base.Twine", qty = 1, dailyCap = 5, category = "material",
        prices = { survivor = { price = 12, bidPrice = 5 } } },
    { id = "lighter", item = "Base.Lighter", qty = 1, dailyCap = 2, category = "tool",
        prices = { survivor = { price = 15, bidPrice = 6 } } },
    { id = "hammer", item = "Base.Hammer", qty = 1, dailyCap = 1, category = "tool",
        prices = { survivor = { price = 80, bidPrice = 30 } } },
    { id = "saw", item = "Base.Saw", qty = 1, dailyCap = 1, category = "tool",
        prices = { survivor = { price = 90, bidPrice = 35 } } },
    { id = "axe", item = "Base.Axe", qty = 1, dailyCap = 1, dailyCapScope = "global", category = "tool",
        prices = { survivor = { price = 150, bidPrice = 60 } } },
}

local md = nil
local file = { items = {}, byId = {}, count = 0, loadedAt = 0, hash = "0" }

-- ---------- currencies ----------

-- Registered, tradable (marketUnit) and not switched off at runtime. There is no "the shop's
-- currency": every price names its own, and a request names the one it wants to pay in.
-- Returns the currency record, or nil plus the refusal code.
local function currencyState(id)
    if not L.isCurrency(id) then return nil, "unknown_currency" end
    local def = Cfg.currency(id)
    if not def then return nil, "unknown_currency" end
    if def.marketUnit ~= true then return nil, "currency_unavailable" end
    if def.enabled == false then return nil, "currency_disabled" end
    return def
end

local function optionInt(key)
    local spec = EC.OPTION_BY_KEY[key]
    if not spec then return 0 end
    local v = EC.sandbox(key, type(spec.default) == "number" and spec.default or 0)
    return type(v) == "number" and math.floor(v) or 0
end

-- How many rows `add` may grow the catalog to: the host's ShopMaxItems, never past the hard
-- ceiling. Lowering it removes nothing; adding is refused until the count is below it.
function Shop.maxItems()
    return math.max(1, math.min(Shop.MAX_SKUS, optionInt("ShopMaxItems")))
end

-- How many shares one order may carry: the host's ShopMaxPerOrder, never past the hard ceiling.
-- Every snapshot carries it (countMax), and an option change pushes a fresh one (ECConfig).
function Shop.countMax()
    return math.max(1, math.min(Shop.COUNT_MAX, optionInt("ShopMaxPerOrder")))
end

-- The gross mint caps of one currency for a reward day. ECConfig owns the effective values
-- (runtime override > sandbox file > code default) and hands them over on the currency record;
-- the sandbox keys in EC.BUYBACK_OPTIONS are the same values read directly when that block is
-- not there. A cap of 0 means this currency does not buy back - it never means "unlimited".
local function buybackCaps(id)
    local def = Cfg.currency(id)
    local caps = def and def.buybackCaps
    if type(caps) == "table" then
        return { account = math.max(0, math.floor(tonumber(caps.account) or 0)),
            server = math.max(0, math.floor(tonumber(caps.server) or 0)) }
    end
    local keys = EC.BUYBACK_OPTIONS and EC.BUYBACK_OPTIONS[id]
    if type(keys) == "table" then
        return { account = optionInt(keys.account), server = optionInt(keys.server) }
    end
    return { account = 0, server = 0 }
end

-- ---------- validation ----------

local function isInt(v, lo, hi)
    return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

local function validId(id)
    return type(id) == "string" and #id <= Shop.ID_MAX and string.match(id, "^[A-Za-z0-9_%-]+$") ~= nil
end

local function itemExists(fullType)
    return type(fullType) == "string" and #fullType <= 128 and EC.itemScript(fullType) ~= nil
end

-- One currency's quote of a SKU: 0 <= bidPrice < price, and the two direction flags. The flags
-- (not a zero price) say whether the SKU sells / is bought back in this currency, so a stopped
-- quote keeps the price it will trade at again when it is switched back on. `prefix` is the
-- quote's own path in the file ("prices.<currency>." or "" for a legacy flat row), so a failure
-- names the field the host actually wrote.
local function validateQuote(raw, prefix)
    if type(raw) ~= "table" then return nil, { code = "not_object", field = string.sub(prefix, 1, -2) } end
    if not isInt(raw.price, 1, Shop.PRICE_MAX) then
        return nil, { code = "range", field = prefix .. "price", min = 1, max = Shop.PRICE_MAX }
    end
    local bid = raw.bidPrice == nil and 0 or raw.bidPrice
    if not isInt(bid, 0, raw.price - 1) then
        return nil, { code = "range", field = prefix .. "bidPrice", min = 0, max = raw.price - 1 }
    end
    if raw.enabled ~= nil and type(raw.enabled) ~= "boolean" then
        return nil, { code = "not_boolean", field = prefix .. "enabled" }
    end
    if raw.buyback ~= nil and type(raw.buyback) ~= "boolean" then
        return nil, { code = "not_boolean", field = prefix .. "buyback" }
    end
    if raw.buyback == true and bid < 1 then
        return nil, { code = "buyback_needs_bid", field = prefix .. "bidPrice" }
    end
    return { price = raw.price, bidPrice = bid, enabled = raw.enabled ~= false, buyback = raw.buyback == true }
end

-- One raw catalog row -> normalised sku or nil, failure. A failure is a code plus the facts the
-- panel words it from (ECWidgets U.fileErrorText) - the row's index and, once it is valid, its
-- id, the JSON field, the bounds - never a sentence.
-- An item this server does not have (its mod is not loaded, or the name is mistyped: nothing tells
-- the two apart) does not fail the row: it comes back with `missing` set. The row keeps its place in
-- the file, its price and its limits, and Shop.quote stops both directions until the item is here
-- again. The mark is never written (rowDocument).
local function validateSku(raw, index, schedules)
    local at = { index = index }
    local function fail(failure)
        failure.index, failure.id = at.index, at.id
        return nil, failure
    end
    if type(raw) ~= "table" then return fail({ code = "row_not_object" }) end
    if not validId(raw.id) then return fail({ code = "bad_id", field = "id", max = Shop.ID_MAX }) end
    at.id = raw.id
    if type(raw.item) ~= "string" or raw.item == "" or #raw.item > 128 or string.find(raw.item, "%c") then
        return fail({ code = "unknown_item", field = "item", item = type(raw.item) == "string" and raw.item or nil })
    end
    local missing = not itemExists(raw.item) or nil
    local qty = raw.qty == nil and 1 or raw.qty
    if not isInt(qty, 1, Shop.QTY_MAX) then return fail({ code = "range", field = "qty", min = 1, max = Shop.QTY_MAX }) end
    local cap = raw.dailyCap == nil and 0 or raw.dailyCap
    if not isInt(cap, 0, Shop.CAP_MAX) then return fail({ code = "range", field = "dailyCap", min = 0, max = Shop.CAP_MAX }) end
    -- Shares, not pieces. Keep the published field names; only the mode determines the period.
    -- Older catalogs omit the scope and remain per-player, per reward day.
    local scope = raw.dailyCapScope == nil and "player" or raw.dailyCapScope
    if scope ~= "player" and scope ~= "global" and scope ~= "lifetime" then
        return fail({ code = "bad_scope", field = "dailyCapScope" })
    end
    -- Both only divide a daily limit the whole server shares, so any other mode refuses them
    -- instead of keeping a rule that does nothing.
    local each = raw.perPlayerCap == nil and 0 or raw.perPlayerCap
    if not isInt(each, 0, Shop.CAP_MAX) then return fail({ code = "range", field = "perPlayerCap", min = 0, max = Shop.CAP_MAX }) end
    local restockText, restock = raw.restockSchedule
    if restockText == "" then restockText = nil end
    if scope ~= "global" and (each > 0 or restockText ~= nil) then
        return fail({ code = "needs_global", field = each > 0 and "perPlayerCap" or "restockSchedule" })
    end
    if restockText ~= nil then
        restock = B.random(restockText, cap)
        if not restock then return fail({ code = "invalid_schedule", field = "restockSchedule" }) end
    end
    local category = raw.category == nil and "other" or raw.category
    if type(category) ~= "string" or category == "" or #category > Shop.CATEGORY_MAX or string.find(category, "%c") then
        return fail({ code = "bad_text", field = "category", max = Shop.CATEGORY_MAX })
    end
    -- the name a bought copy carries: none (or an empty one) sends the item under its own name
    local name = raw.name
    if name == "" then name = nil end
    if name ~= nil and (type(name) ~= "string" or #name > Shop.NAME_MAX or string.find(name, "%c")) then
        return fail({ code = "bad_text", field = "name", max = Shop.NAME_MAX })
    end
    -- an item with a fluid container never shows a name of its own (EC.hidesItemName): a name
    -- nobody would see is refused, not stored
    if name ~= nil and not missing and EC.hidesItemName(raw.item) then
        return fail({ code = "name_not_shown", field = "name" })
    end
    if raw.enabled ~= nil and type(raw.enabled) ~= "boolean" then return fail({ code = "not_boolean", field = "enabled" }) end
    local bcap = raw.buybackCap == nil and 0 or raw.buybackCap
    if not isInt(bcap, 0, Shop.CAP_MAX) then return fail({ code = "range", field = "buybackCap", min = 0, max = Shop.CAP_MAX }) end
    local text, schedule = raw.buybackSchedule
    if text == "" then text = nil end
    if type(text) == "string" and string.sub(text, 1, 2) == "R:" then
        schedule = B.random(text, bcap)
        if not schedule then return fail({ code = "invalid_schedule", field = "buybackSchedule" }) end
    elseif text ~= nil then
        schedule = schedules and schedules[text] or B.parse(text, bcap)
        if not schedule or schedule.totals[#schedule.totals] ~= bcap then
            return fail({ code = "invalid_schedule", field = "buybackSchedule" })
        end
        if schedules then schedules[text] = schedule end
    end
    local prices, quoted = {}, 0
    if raw.prices ~= nil then
        if type(raw.prices) ~= "table" then return fail({ code = "not_object", field = "prices" }) end
        -- a row cannot be both shapes: which of the two the old flat price meant would be a guess
        if raw.price ~= nil or raw.bidPrice ~= nil or raw.buyback ~= nil then
            return fail({ code = "mixed_prices", field = "prices" })
        end
        for currency, quote in pairs(raw.prices) do
            if not L.isCurrency(currency) then
                return fail({ code = "unknown_currency", field = "prices", currency = tostring(currency) })
            end
            local q, err = validateQuote(quote, "prices." .. currency .. ".")
            if not q then return fail(err) end
            prices[currency] = q
            quoted = quoted + 1
        end
    elseif raw.price ~= nil then
        -- legacy single-currency row, normalised once here: the sale direction was the SKU's own
        -- enabled flag, so the quote itself is on
        local q, err = validateQuote({ price = raw.price, bidPrice = raw.bidPrice, enabled = true, buyback = raw.buyback }, "")
        if not q then return fail(err) end
        prices[L.LEGACY_CURRENCY] = q
        quoted = 1
    end
    if quoted == 0 then return fail({ code = "no_price", field = "prices" }) end
    return {
        id = raw.id, item = raw.item, missing = missing, name = name, qty = qty, dailyCap = cap, dailyCapScope = scope,
        perPlayerCap = each, restockSchedule = restockText, restock = restock,
        category = category, enabled = raw.enabled ~= false, buybackCap = bcap, prices = prices,
        buybackSchedule = text, schedule = schedule,
    }
end

-- ---------- cross-SKU price safety (spec contract 10) ----------
--
-- Every enabled quote is turned into a per-item rate first: one copy of a fullType costs
-- price/qty to buy in that currency and earns bidPrice/qty to sell, so two SKUs of the same item
-- with different bundle sizes are compared on the same scale. A catalog is refused when a cycle
-- over those rates ends with more money than it started with: the same currency (buy from one
-- SKU, sell to another) or a two-currency loop (buy in A and sell in B, buy in B and sell in A).
-- Only directions that are actually switched on count. There is no exchange rate here and none
-- is invented: the loop is closed by the shop's own quotes, which is exactly what makes it free
-- money. A daily cap rations an exploit, it never closes one, so caps are not part of this.

-- Profit of a cycle is compared with a tolerance that is far below one coin on the largest
-- allowed price (1e-9 relative) and far above the noise of four double multiplications (~4e-16).
local ARBITRAGE_EPSILON = 1e-12

local function bestRates(items)
    local byItem = {}
    for _, sku in ipairs(items) do
        local row = byItem[sku.item]
        if not row then
            row = { ask = {}, bid = {} }
            byItem[sku.item] = row
        end
        for currency, q in pairs(sku.prices) do
            -- sku.enabled is the sale switch: it closes the way in, never the way out. A row
            -- taken off the shelf still buys back, so its bid stays in the loop check - leaving
            -- it out would open exactly the gap the sale switch is not supposed to open.
            if sku.enabled and q.enabled then
                local best = row.ask[currency]
                -- cheapest way in: q.price / sku.qty per copy (cross-multiplied, exact)
                if not best or q.price * best.qty < best.price * sku.qty then
                    row.ask[currency] = { price = q.price, qty = sku.qty, id = sku.id }
                end
            end
            if q.buyback and q.bidPrice > 0 then
                local best = row.bid[currency]
                if not best or q.bidPrice * best.qty > best.price * sku.qty then
                    row.bid[currency] = { price = q.bidPrice, qty = sku.qty, id = sku.id }
                end
            end
        end
    end
    return byItem
end

-- nil, or { code = "arbitrage", id, currency, otherId, otherCurrency, cycle? } naming the two
-- quotes that close the loop (the buy side first). It is both the refusal's extra and a load
-- failure, so the panel words it the same way wherever it shows up.
local function arbitrage(items)
    local byItem = bestRates(items)
    for _, row in pairs(byItem) do
        for currency, bid in pairs(row.bid) do
            local ask = row.ask[currency]
            -- integers below 1e9 * 50: the cross product is exact in a double
            if ask and bid.price * ask.qty > ask.price * bid.qty then
                return { code = "arbitrage", field = "prices", id = ask.id, currency = currency, otherId = bid.id, otherCurrency = currency }
            end
        end
    end
    local best = {}
    for _, row in pairs(byItem) do
        for from, ask in pairs(row.ask) do
            for to, bid in pairs(row.bid) do
                if from ~= to then
                    local ratio = (bid.price * ask.qty) / (ask.price * bid.qty)
                    local key = from .. "\1" .. to
                    local prev = best[key]
                    if not prev or ratio > prev.ratio then
                        best[key] = { ratio = ratio, from = from, to = to, askId = ask.id, bidId = bid.id }
                    end
                end
            end
        end
    end
    for _, leg in pairs(best) do
        local back = best[leg.to .. "\1" .. leg.from]
        if back and leg.ratio * back.ratio > 1 + ARBITRAGE_EPSILON then
            return { code = "arbitrage", field = "prices", id = leg.askId, currency = leg.from,
                otherId = back.askId, otherCurrency = back.from, cycle = true }
        end
    end
    return nil
end

-- The decoder says "<what> at <pos> near '...'": the line is what a host can go and look at.
local function jsonFailure(text, err)
    local at = string.match(tostring(err), " at (%d+) near ")
    local pos = at and tonumber(at)
    if not pos then return { code = "json" } end
    local _, breaks = string.gsub(string.sub(text, 1, pos - 1), "\n", "")
    return { code = "json", line = breaks + 1 }
end

-- parsed, or nil, failure, error code (nil = catalog_invalid).
local function parseCatalog(text)
    local doc, err = EC.jsonDecode(text)
    if doc == nil then
        EC.log("catalog.json is not JSON: " .. tostring(err))
        return nil, jsonFailure(text, err)
    end
    local rows = type(doc) == "table" and doc.items or nil
    if type(rows) ~= "table" then return nil, { code = "no_items", field = "items" } end
    -- the decoder reads {} and [] alike: an object where the list belongs would be an empty shop
    if not string.find(text, '"items"%s*:%s*%[') then return nil, { code = "no_items", field = "items" } end
    if #rows > Shop.MAX_SKUS then return nil, { code = "too_many", field = "items", max = Shop.MAX_SKUS } end
    local items, byId, schedules = {}, {}, {}
    for i, raw in ipairs(rows) do
        local sku, e = validateSku(raw, i, schedules)
        if not sku then return nil, e end
        if byId[sku.id] then return nil, { code = "duplicate_id", field = "id", index = i, id = sku.id } end
        byId[sku.id] = sku
        items[#items + 1] = sku
    end
    local conflict = arbitrage(items)
    if conflict then return nil, conflict, "arbitrage_rejected" end
    return { items = items, byId = byId, schedules = schedules }
end

-- ---------- file ----------

local function readFile()
    if not EC.Storage.clear(Shop.FILE) or EC.Storage.exists(Shop.FILE) ~= true then return nil end
    local lines = EC.Storage.read(Shop.FILE, Shop.FILE_LINES_MAX)
    return lines and table.concat(lines, "\n") or nil
end

-- The document shape of one row: always the current one, whatever shape it was read from.
local function rowDocument(row)
    local prices = {}
    for currency, q in pairs(row.prices or {}) do
        prices[currency] = { price = q.price, bidPrice = q.bidPrice or 0,
            enabled = q.enabled ~= false, buyback = q.buyback == true }
    end
    return {
        id = row.id, item = row.item, name = row.name, qty = row.qty, category = row.category,
        enabled = row.enabled ~= false, dailyCap = row.dailyCap,
        dailyCapScope = row.dailyCapScope,
        -- written only when set: a catalog that uses neither keeps the bytes it always had
        perPlayerCap = (row.perPlayerCap or 0) > 0 and row.perPlayerCap or nil, restockSchedule = row.restockSchedule,
        buybackCap = row.buybackCap or 0, buybackSchedule = row.buybackSchedule, prices = prices,
    }
end

-- Canonical serialisation: one SKU per line so a host can still hand-edit the file.
local function catalogLines(rows)
    local lines = { "{", '  "items": [' }
    for i, row in ipairs(rows) do
        lines[#lines + 1] = "    " .. EC.jsonEncode(rowDocument(row)) .. (i < #rows and "," or "")
    end
    lines[#lines + 1] = "  ]"
    lines[#lines + 1] = "}"
    return lines
end

local function writeCatalog(rows)
    return EC.Storage.commit(Shop.FILE, catalogLines(rows), Shop.FILE_LINES_MAX)
end

-- What the file looks like while the host has never changed it (ECStorageJoin).
function Shop.defaultLines() return catalogLines(Shop.DEFAULT_ITEMS) end

local function hashOf(text)
    return EC.hashHex(EC.hashUpdate(EC.hashInit(), text))
end

local function anyBuyback(sku)
    for _, q in pairs(sku.prices) do
        if q.buyback and q.bidPrice > 0 then return true end
    end
    return false
end

-- Both the open lots and the next usable release use a sorted cumulative column.
local function lastAtMost(values, key)
    local lo, hi = 0, #values
    while lo < hi do
        local mid = math.floor((lo + hi + 1) / 2)
        if values[mid] <= key then lo = mid else hi = mid - 1 end
    end
    return lo
end

local function resetMinute()
    local hour = EC.sandbox("RewardDayResetHour", 0)
    return (hour >= 0 and hour <= 23) and hour * 60 or 0
end

-- A single private draw key survives world rollbacks. Never adopt a new key just
-- because an existing file was unreadable, empty or left with a pending write.
local drawKey
local function readDrawKey()
    local path, storage = Shop.SEED_FILE, EC.Storage
    if not storage.clear(path) then return nil end
    local rows = storage.read(path, 1)
    if not rows then return nil end
    local uuid = rows[1]
    if not uuid then
        if storage.exists(path) ~= false or storage.exists(path .. ".pending.json") ~= false then return nil end
        uuid = getRandomUUID()
    end
    if type(uuid) ~= "string" or #uuid ~= 36 or string.find(uuid, "%u") then return nil end
    if not string.match(uuid, "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") then
        return nil
    end
    if not rows[1] and not storage.commit(path, { uuid }, 1, false, 0) then return nil end
    local hex, key = string.gsub(uuid, "-", ""), {}
    for i = 1, 32, 4 do key[#key + 1] = tonumber(string.sub(hex, i, i + 3), 16) end
    return key
end

local function prepareDraws(items)
    if drawKey then return true end
    for _, sku in ipairs(items) do
        if sku.restock or (sku.schedule and sku.schedule.minB) then
            drawKey = readDrawKey()
            if not drawKey then EC.log("buyback draw key unavailable; check " .. Shop.SEED_FILE .. " and its .pending.json") end
            return drawKey ~= nil
        end
    end
    return true
end

-- Keep products exact in doubles and the quotient below Kahlua's signed int limit.
-- The draw sequence depends only on the server, reward date and SKU, not read order.
local PRIME = 67108859
local function mix(value)
    for i = 1, 8 do
        local x = (value + drawKey[i]) % PRIME
        value = ((x * x) % PRIME * x) % PRIME
    end
    return value
end

local function drawFor(rule, cap, label)
    local state = 0
    for i = 1, #label do state = mix(state + string.byte(label, i)) end
    local counter = 0
    return B.roll(rule, cap, function(n)
        counter = counter + 1
        return math.floor(mix(state + counter) * n / PRIME)
    end)
end

local function scheduleAt(sku, key)
    local rule = sku.schedule
    if not rule or not rule.minB then return rule end
    if sku.drawDay ~= key then
        sku.draw, sku.drawDay = drawFor(rule, sku.buybackCap, key .. ":" .. sku.id), key
    end
    return sku.draw
end

-- A SKU id has no colon, so the sale side never shares a draw with a buyback.
local function restockAt(sku, key)
    if sku.restock and sku.restockDay ~= key then
        sku.restockDraw, sku.restockDay = drawFor(sku.restock, sku.dailyCap, key .. ":restock:" .. sku.id), key
    end
    return sku.restockDraw
end

-- One ordered list of distinct minutes for the entire catalog. At most one refresh per
-- boundary, even if hundreds of rows have the same schedule or a clock jump skips a day.
local boundaries = {}
local lastCheck, windowDay, windowEnd, windowReset, windowShift
-- The latest clock reading so far: a clock that steps back never announces a restock again.
local latestMs
local function setWindow(ms, start, reset)
    local index = lastAtMost(boundaries, math.floor((ms - start) / 60000))
    windowDay = start
    windowEnd = start + (boundaries[index + 1] or 1440) * 60000
    windowReset, windowShift, lastCheck = reset, R.resetShiftMs(), ms
    latestMs = math.max(latestMs or ms, ms)
end

local function indexSchedules(ms)
    boundaries = {}
    local seen, key = {}, R.dayKey(ms)
    for _, schedule in pairs(file.schedules) do
        for _, minute in ipairs(schedule.minutes) do seen[minute] = true end
    end
    for _, sku in ipairs(file.items) do
        if sku.schedule and sku.schedule.minB then
            for _, minute in ipairs(scheduleAt(sku, key).minutes) do seen[minute] = true end
        end
        if sku.restock then
            for _, minute in ipairs(restockAt(sku, key).minutes) do seen[minute] = true end
        end
    end
    for minute = 0, 1439 do
        if seen[minute] then boundaries[#boundaries + 1] = minute end
    end
    setWindow(ms, R.dayStartMs(ms), resetMinute())
end

-- Adopt only a fully parsed read. Failed panel writes must not alter the live catalog.
-- Returns ok, error code, failure: the code is what a reply carries (a refused reload says
-- arbitrage_rejected, not just "the file is invalid") and the failure is the code-and-facts
-- table the panel words (see validateSku).
local function loadCatalog(text)
    file.seen = text
    local parsed, failure, code = parseCatalog(text)
    if not parsed then
        file.errorCode, file.errorDetail = code or "catalog_invalid", failure
        EC.log("catalog.json rejected: " .. EC.jsonEncode(failure))
        return false, file.errorCode, failure
    end
    if not prepareDraws(parsed.items) then
        file.errorCode, file.errorDetail = "buyback_seed", nil
        return false, file.errorCode
    end
    file.items, file.byId, file.count = parsed.items, parsed.byId, #parsed.items
    file.schedules = parsed.schedules
    -- the per-copy weight estimate is taken once here (cached per fullType in ECMailbox), so a
    -- snapshot never builds items just to say how heavy a purchase would be
    file.loadedAt = EC.now()
    local revision = hashOf(text)
    -- A same-content reload between a release and the tick must not consume the release.
    if revision ~= file.hash or not windowDay then indexSchedules(file.loadedAt) end
    local missing = {}
    for _, sku in ipairs(file.items) do
        if sku.missing then missing[#missing + 1] = sku.id .. "=" .. sku.item else sku.weight = M.scriptWeight(sku.item) end
    end
    file.missing = #missing > 0 and #missing or nil
    file.paused = table.concat(missing, ",")
    if file.missing then
        EC.log("catalog: " .. #missing .. " row(s) paused, their item is not on this server: "
            .. table.concat(missing, ", ", 1, math.min(#missing, 20)))
    end
    file.errorCode, file.errorDetail = nil, nil
    file.hash = revision
    return true
end

-- Only initial loading may create the default file; write verification never does.
function Shop.load()
    local text = readFile()
    if text == nil then
        if EC.Storage.exists(Shop.FILE) ~= false then
            file.errorCode, file.errorDetail = "file_unreadable", nil
            return false, file.errorCode
        end
        if not writeCatalog(Shop.DEFAULT_ITEMS) then
            file.errorCode, file.errorDetail = "file_write_failed", nil
            return false, file.errorCode
        end
        text = readFile() or ""
    end
    return loadCatalog(text)
end

function Shop.fileStatus()
    return { count = file.count, missing = file.missing, loadedAt = file.loadedAt,
        errorCode = file.errorCode, errorDetail = file.errorDetail,
        path = file.errorCode == "buyback_seed" and Shop.SEED_FILE or Shop.FILE }
end

-- ---------- catalog view ----------

function Shop.revision()
    return file.hash
end

function Shop.sku(id)
    local base = type(id) == "string" and file.byId[id] or nil
    if not base then return nil end
    local prices = {}
    for currency, q in pairs(base.prices) do
        prices[currency] = { price = q.price, bidPrice = q.bidPrice, enabled = q.enabled, buyback = q.buyback }
    end
    return {
        id = base.id, item = base.item, missing = base.missing, name = base.name, qty = base.qty, category = base.category,
        dailyCap = base.dailyCap, dailyCapScope = base.dailyCapScope or "player", enabled = base.enabled,
        perPlayerCap = base.perPlayerCap > 0 and base.perPlayerCap or nil,
        weight = base.weight, buybackCap = base.buybackCap, prices = prices,
    }
end

-- The one place a request's currency becomes a price. `direction` is "buy" or "sell". It never
-- falls back to another currency: a quote that is not there is not a free one.
-- Returns the quote, or nil plus one of unknown_currency / currency_disabled /
-- currency_unavailable / currency_closed / invalid_args / item_unavailable.
function Shop.quote(sku, currency, direction)
    if type(currency) ~= "string" or currency == "" then return nil, "invalid_args" end
    if sku and sku.missing then return nil, "item_unavailable" end
    local def, err = currencyState(currency)
    if not def then return nil, err end
    local q = sku and sku.prices and sku.prices[currency] or nil
    if not q then return nil, "currency_unavailable" end
    if direction == "buy" then
        if not q.enabled then return nil, "currency_closed" end
    else
        if not q.buyback or q.bidPrice < 1 then return nil, "currency_closed" end
        local caps = buybackCaps(currency)
        if caps.account <= 0 or caps.server <= 0 then return nil, "currency_closed" end
    end
    return q
end

-- Day buckets (reward day) with the same 31-day retention: store[day] = byKey. Returns the day
-- table or nil when it does not exist and create is false.
local function dayTable(store, day, create)
    local byDay = store[day]
    if not byDay then
        if not create then return nil end
        byDay = {}
        store[day] = byDay
        local oldest = R.dayKey(EC.now() - Shop.DAILY_KEEP_DAYS * 86400000)
        local stale = {}
        for k in pairs(store) do if k < oldest then stale[#stale + 1] = k end end
        for _, k in ipairs(stale) do store[k] = nil end
    end
    return byDay
end

local function dailyRow(day, username, create)
    local byDay = dayTable(md.shopDaily, day, create)
    if not byDay then return nil end
    local row = byDay[username]
    if not row and create then
        row = {}
        byDay[username] = row
    end
    return row
end

-- Volatile per-day totals for the global scope. md.shopDaily is the persistent daily source;
-- this only caches "shares of this SKU the whole server bought today" so a snapshot does
-- not walk every account for every SKU. It is rebuilt on demand from shopDaily (which the buy
-- path has already updated), and a successful buy adds to it only when it is already built for
-- that day - otherwise the first rebuild after that buy would count it twice. Shop.init clears
-- it; a day change rebuilds it; changing a SKU's scope or cap never clears usage.
local totals = { day = nil, byId = nil }

local function globalToday(id, ms)
    local day = R.dayKey(ms)
    if totals.day ~= day or not totals.byId then
        local acc = {}
        local byDay = md.shopDaily[day]
        if byDay then
            for _, row in pairs(byDay) do
                for sku, n in pairs(row) do acc[sku] = (acc[sku] or 0) + (tonumber(n) or 0) end
            end
        end
        totals.day, totals.byId = day, acc
    end
    return totals.byId[id] or 0
end

-- Snapshot, purchase guard and reply use the same scope-aware count, always across currencies.
function Shop.used(username, id, ms)
    local base = type(id) == "string" and file.byId[id] or nil
    if base and base.dailyCapScope == "lifetime" then
        local row = md.shopLifetime[username]
        return row and row[id] or 0
    end
    if base and base.dailyCapScope == "global" then return globalToday(id, ms) end
    local row = dailyRow(R.dayKey(ms), username, false)
    return row and row[id] or 0
end

-- What a restocked row has on the shelf. Like the buyback side, the day's draw and the shares
-- sold today are all there is: nothing is stored per release, so a restart, a pause over a release
-- or an edited rule can neither release a share twice nor lose one.
local function onShelf(base, used, ms)
    local drawn = restockAt(base, R.dayKey(ms))
    local open = drawn.totals[lastAtMost(drawn.minutes, math.floor((ms - R.dayStartMs(ms)) / 60000))] or 0
    return math.max(0, open - used), math.max(open, used) < base.dailyCap and B.RANDOM_MORE or B.RANDOM_LAST
end

-- The sale limits of one catalog row for one account, the one answer the guard, the list and every
-- reply give: shares counted against its cap, shares left to buy (nil = no cap), whether more
-- arrive today (restocked rows only), and on a server-wide row this account's own shares today.
-- Such a row's first number is what everyone bought: it stays on the server and the admin page.
local function saleState(base, username, ms)
    local used = Shop.used(username, base.id, ms)
    local left, rs, mine
    if base.restock then left, rs = onShelf(base, used, ms)
    elseif base.dailyCap > 0 then left = math.max(0, base.dailyCap - used) end
    if base.dailyCapScope == "global" then
        local row = dailyRow(R.dayKey(ms), username, false)
        mine = row and row[base.id] or 0
    end
    return used, left, rs, mine
end

local function noteBuy(day, username, id, count)
    local row = dailyRow(day, username, true)
    row[id] = (row[id] or 0) + count
    if totals.day == day and totals.byId then totals.byId[id] = (totals.byId[id] or 0) + count end
    -- Count even unlimited/daily sales so switching modes never grants a fresh lifetime allowance.
    -- One number per purchased SKU, not a permanent log of individual orders.
    local lifetime = md.shopLifetime[username]
    if not lifetime then
        lifetime = {}
        md.shopLifetime[username] = lifetime
    end
    lifetime[id] = (lifetime[id] or 0) + count
    return lifetime[id]
end

-- ---------- buyback day buckets ----------

-- The coin caps are per currency, the share cap is one pool across them (spec contract 8):
-- { v = 2, byCurrency = { [currency] = coins }, accounts = { [username\1currency] = coins },
--   skus = { [id] = shares } }.
local function accountKey(username, currency)
    return tostring(username) .. "\1" .. tostring(currency)
end

-- A bucket from the single-currency shop: one bare coin total and one bare number per account,
-- all of it minted in the currency the shop had then. Normalised once, in place.
local function normalizeBuyback(t)
    if t.v ~= Shop.BUYBACK_DAY_VERSION then
        local byCurrency, accounts = {}, {}
        local legacyTotal = tonumber(t.total) or 0
        if legacyTotal > 0 then byCurrency[L.LEGACY_CURRENCY] = legacyTotal end
        if type(t.accounts) == "table" then
            for name, coins in pairs(t.accounts) do
                local n = tonumber(coins)
                if n then accounts[accountKey(name, L.LEGACY_CURRENCY)] = n end
            end
        end
        t.byCurrency, t.accounts = byCurrency, accounts
        t.skus = type(t.skus) == "table" and t.skus or {}
        t.total = nil
        t.v = Shop.BUYBACK_DAY_VERSION
    end
    return t
end

local function buybackDay(ms, create)
    local t = dayTable(md.shopBuyback, R.dayKey(ms), create)
    if not t then return nil end
    return normalizeBuyback(t)
end

function Shop.buybackEnabled()
    return EC.sandbox("ShopBuybackEnabled", false) == true
end

-- Changing a schedule never changes the daily bucket. If today's sales already exceed
-- the edited split, skip releases that still leave zero room.
local function availability(sku, day, minute, reset, key)
    if not sku or sku.buybackCap == 0 then return nil end
    local used = day and day.skus[sku.id] or 0
    local schedule = scheduleAt(sku, key)
    if not schedule then return math.max(0, sku.buybackCap - used) end
    local times, totals = schedule.minutes, schedule.totals
    local open = totals[lastAtMost(times, minute)] or 0
    local spent = math.max(open, used)
    if sku.schedule.minB then
        return math.max(0, open - used), spent < sku.buybackCap and B.RANDOM_MORE or B.RANDOM_LAST
    end
    local i = lastAtMost(totals, spent) + 1
    local nextDay = i > #times
    if nextDay then i, spent = 1, 0 end
    return math.max(0, open - used), B.summary(#times, reset + times[i], totals[i] - spent, nextDay)
end

local function skuAvailability(id, ms)
    local sku = type(id) == "string" and file.byId[id] or nil
    if not sku or sku.buybackCap == 0 then return nil end
    local minute = sku.schedule and math.floor((ms - R.dayStartMs(ms)) / 60000)
    return availability(sku, buybackDay(ms, false), minute, sku.schedule and resetMinute(),
        sku.schedule and sku.schedule.minB and R.dayKey(ms))
end

function Shop.buybackSkuRoom(id, ms)
    local remaining = skuAvailability(id, ms)
    return remaining
end

-- The editor fetches the full text for one SKU, tied to the revision being edited.
function Shop.scheduleDetail(id, revision, ms)
    if not validId(id) then return { ok = false, error = "invalid_args" } end
    if revision ~= file.hash then return { ok = false, error = "catalog_stale" } end
    local row = file.byId[id]
    if not row then return { ok = false, error = "unknown_sku" } end
    local day = buybackDay(ms, false)
    local reset, key = resetMinute(), R.dayKey(ms)
    local function tableText(drawn)
        local parts = {}
        for i, offset in ipairs(drawn.minutes) do
            parts[i] = offset .. ":" .. (drawn.totals[i] - (drawn.totals[i - 1] or 0))
        end
        return table.concat(parts, ",")
    end
    local random = row.schedule and row.schedule.minB
    return { ok = true, revision = revision, scheduleId = id, buybackSchedule = row.buybackSchedule or "",
        buybackToday = random and tableText(scheduleAt(row, key)) or nil,
        restockSchedule = row.restockSchedule or "",
        restockToday = row.restock and tableText(restockAt(row, key)) or nil,
        day = (random or row.restock) and key or nil,
        resetMinute = reset, zoneMinutes = reset - R.resetShiftMs() / 60000,
        nowMinute = (reset + math.floor((ms - R.dayStartMs(ms)) / 60000)) % 1440,
        buybackUsed = day and day.skus[id] or 0, restockUsed = globalToday(id, ms) }
end

-- Room for a sale now: daily coins per currency for the account and server, and currently
-- available shares for the SKU across currencies.
function Shop.buybackRoom(username, id, ms, currency)
    local t = buybackDay(ms, false)
    local caps = buybackCaps(currency)
    return {
        currency = currency,
        account = math.max(0, caps.account - ((t and t.accounts[accountKey(username, currency)]) or 0)),
        server = math.max(0, caps.server - ((t and t.byCurrency[currency]) or 0)),
        accountCap = caps.account, serverCap = caps.server,
        sku = Shop.buybackSkuRoom(id, ms),
    }
end

-- Per-currency buyback state for one player: what the shop page shows next to the currency
-- picker. A currency whose caps are 0, that is switched off, or that is not tradable at all is
-- `enabled = false` with its own numbers still visible.
function Shop.buybackByCurrency(username, ms)
    local on = Shop.buybackEnabled()
    local out = {}
    for _, id in ipairs(EC.CURRENCY_ORDER) do
        local room = Shop.buybackRoom(username, nil, ms, id)
        local def = currencyState(id)
        out[id] = {
            enabled = on and def ~= nil and room.accountCap > 0 and room.serverCap > 0,
            accountRemaining = room.account, serverRemaining = room.server,
            accountCap = room.accountCap, serverCap = room.serverCap,
        }
    end
    return out
end

-- The buyback block every reply that names one SKU carries: the per-currency coin room, and the
-- share room of that SKU beside it (shares are one pool across currencies, so they are a single
-- number and not part of byCurrency).
function Shop.buybackView(username, ms, id)
    local remaining, bs = skuAvailability(id, ms)
    return { enabled = Shop.buybackEnabled(), skuRemaining = remaining, bs = bs,
        byCurrency = Shop.buybackByCurrency(username, ms) }
end

function Shop.buybackStatus(ms)
    ms = ms or EC.now()
    local t = buybackDay(ms, false)
    local byCurrency = {}
    for _, id in ipairs(EC.CURRENCY_ORDER) do
        local caps = buybackCaps(id)
        byCurrency[id] = { mintedToday = (t and t.byCurrency[id]) or 0,
            accountCap = caps.account, serverCap = caps.server }
    end
    return { enabled = Shop.buybackEnabled(), byCurrency = byCurrency }
end

local function noteBuyback(ms, username, currency, sku, total, count)
    local day = buybackDay(ms, true)
    day.byCurrency[currency] = (day.byCurrency[currency] or 0) + total
    local key = accountKey(username, currency)
    day.accounts[key] = (day.accounts[key] or 0) + total
    if sku ~= nil and count > 0 then day.skus[sku] = (day.skus[sku] or 0) + count end
end

-- The client list: every SKU with this player's remaining caps. A disabled one is in it too: the
-- admin page edits it, and the player's page still offers what its buyback quotes buy back.
function Shop.snapshot(username, ms, ...)
    local admin = ...
    ms = ms or EC.now()
    local items = {}
    local day = buybackDay(ms, false)
    local reset, finish = resetMinute(), R.nextResetMs(ms)
    local minute = 1440 - math.ceil((finish - ms) / 60000)
    local key = drawKey and R.dayKey(ms)
    for _, base in ipairs(file.items) do
        local sku = Shop.sku(base.id)
        local mine
        sku.used, sku.remaining, sku.rs, mine = saleState(base, username, ms)
        if not admin then
            sku.mine = mine
            if mine then sku.used = nil end
            -- the day's total is the sum of the hidden releases
            if base.restock then sku.dailyCap = nil end
        end
        if base.schedule or anyBuyback(sku) then
            sku.buybackRemaining, sku.bs = availability(base, day, minute, reset, key)
            -- A one-batch daily limit is also the exact size of the hidden release.
            if not admin and B.isRandom(sku.bs) then sku.buybackCap = nil end
        end
        items[#items + 1] = sku
    end
    EC.sortSafe(items, function(a, b)
        if a.category ~= b.category then return a.category < b.category end
        return a.id < b.id
    end)
    return {
        account = username, revision = Shop.revision(), items = items, count = #items,
        file = admin and Shop.fileStatus() or nil, dayEndsMs = finish, countMax = Shop.countMax(),
        resetMinute = reset, zoneMinutes = reset - R.resetShiftMs() / 60000, nowMinute = (reset + minute) % 1440,
        itemsMax = Shop.ITEMS_PER_BUY_MAX,
        maxItems = Shop.maxItems(),
        buyback = { enabled = Shop.buybackEnabled(), byCurrency = Shop.buybackByCurrency(username, ms) },
    }
end

-- ---------- admin edits (written to the file) ----------

-- Only broadcasts are shared history: a private read must not create a gap for other players.
local shopSeq = 0
Shop.pushedSeq = 0
local function stamp(payload, broadcast)
    shopSeq = shopSeq + 1
    payload.shopSeq, payload.through = shopSeq, Shop.pushedSeq
    if broadcast then Shop.pushedSeq = shopSeq end
    return payload
end

local function pushList(p, account, ms)
    local snap = Shop.snapshot(account, ms)
    snap.atTerminal = T.near(p)
    snap.unclaimed = M.unclaimed(account)
    S.reply(p, "shop.list", stamp(snap, false))
end

-- Every online player gets a fresh snapshot: the list they are looking at must not go stale
-- after an admin took something off the shelf or repriced it.
function Shop.pushAll()
    -- One boundary for the whole reset, even though each wallet gets its own list.
    shopSeq = shopSeq + 1
    Shop.pushedSeq = shopSeq
    local ms = EC.now()
    S.forEachOnline(function(p, account) pushList(p, account, ms) end)
end

-- One notice per restock, only while the server is running: `since` is the last clock reading
-- before this tick, so a start, an edit, a moved reset or a clock put back announces nothing.
-- Every wallet gets the rows it may still buy, never an amount or a time. `through` lets a client
-- that hears this before the restock itself wait for it (packets arrive in no fixed order).
local function announceRestocks(ms, since)
    if not EC.sandbox("ShopRestockNotice", true) then return end
    local key, start = R.dayKey(ms), R.dayStartMs(ms)
    local before, minute = math.floor((since - start) / 60000), math.floor((ms - start) / 60000)
    local fresh = {}
    for _, base in ipairs(file.items) do
        local drawn = base.enabled and restockAt(base, key)
        if drawn and lastAtMost(drawn.minutes, minute) > lastAtMost(drawn.minutes, before)
            and onShelf(base, globalToday(base.id, ms), ms) > 0 then
            for _, currency in ipairs(EC.CURRENCY_ORDER) do
                if Shop.quote(base, currency, "buy") then fresh[#fresh + 1] = base; break end
            end
        end
    end
    if #fresh == 0 then return end
    S.forEachOnline(function(p, account)
        local ids, row = {}, dailyRow(key, account, false)
        for _, base in ipairs(fresh) do
            if base.perPlayerCap == 0 or (row and row[base.id] or 0) < base.perPlayerCap then ids[#ids + 1] = base.id end
        end
        if #ids > 0 then S.reply(p, "shop.restocked", { account = account, ids = ids, through = Shop.pushedSeq }) end
    end)
end

-- Coin allowances are private and reset even for all-day catalogs. Within a day only
-- the affected SKU allowances move, and those are shared by all players.
S.addTick(function()
    if not windowDay then return end
    local ms = EC.now()
    if ms >= lastCheck and ms - lastCheck < 1000 and ms < windowEnd then return end
    local from, untilMs, reset, previous, since = windowDay, windowEnd, windowReset, lastCheck, latestMs
    local start, currentReset = R.dayStartMs(ms), resetMinute()
    -- a timezone moved by a whole day (UTC-12 to UTC+12) starts at the same instant under another
    -- date, and the date is what every bucket and draw is keyed by
    local moved = reset ~= currentReset or windowShift ~= R.resetShiftMs()
    if from ~= start or moved then
        indexSchedules(ms)
        Shop.pushAll()
    else
        setWindow(ms, start, reset)
        if untilMs == windowEnd then return end
        local before = math.floor((previous - windowDay) / 60000)
        local minute = math.floor((ms - windowDay) / 60000)
        local day, items, key = buybackDay(ms, false), {}, drawKey and R.dayKey(ms)
        for _, sku in ipairs(file.items) do
            local schedule, row = scheduleAt(sku, key), nil
            local times = schedule and schedule.minutes
            if times and lastAtMost(times, before) ~= lastAtMost(times, minute) then
                local left, bs = availability(sku, day, minute, reset, key)
                row = { id = sku.id, buybackRemaining = left, bs = bs }
            end
            -- one row per SKU: a client reads each direction by its own state (bs, rs)
            local drawn = restockAt(sku, key)
            if drawn and lastAtMost(drawn.minutes, before) ~= lastAtMost(drawn.minutes, minute) then
                row = row or { id = sku.id }
                row.remaining, row.rs = onShelf(sku, globalToday(sku.id, ms), ms)
            end
            if row then items[#items + 1] = row end
        end
        S.broadcast("shop.slots", stamp({ revision = file.hash, items = items, nowMinute = (reset + minute) % 1440 }, true))
    end
    if not moved then announceRestocks(ms, since) end
    if X.onViewsChanged then X.onViewsChanged(nil, { shop = true }, nil) end
end)

-- A global-cap SKU changes for everyone the moment anyone buys it: send that one row's remaining
-- (nil without a shared total) instead of pushing the whole catalog to every player on every purchase.
-- Only the wallet that bought also gets its own count (`mine`), on every login.
local function pushStock(id, remaining, account, mine)
    local push, own = stamp({ id = id, remaining = remaining, revision = Shop.revision() }, true), { mine = mine }
    for k, v in pairs(push) do own[k] = v end
    S.forEachOnline(function(p, name) S.reply(p, "shop.stock", name == account and own or push) end)
end

-- Both edits verify the snapshot and the disk before writing a candidate list. The loaded
-- catalog changes only after read-back succeeds; a read-back failure never creates defaults.
local function currentCatalog(expectedRevision)
    if expectedRevision ~= nil and expectedRevision ~= file.hash then return false end
    local onDisk = readFile()
    return onDisk ~= nil and hashOf(onDisk) == file.hash
end

local function commitCatalog(items, expectedRevision)
    if not currentCatalog(expectedRevision) then return false, "catalog_stale" end
    if not prepareDraws(items) then return false, "buyback_seed" end
    if not writeCatalog(items) then return false, "file_write_failed" end
    local written = readFile()
    if written == nil then return false, "file_write_failed" end
    local ok, err = loadCatalog(written)
    if not ok then
        EC.log("catalog.json unreadable after the panel wrote it: " .. tostring(err))
        return false, "file_write_failed"
    end
    return true
end

-- One patch value on its own; the cross-field rules (bidPrice < price, buyback needs a bid, the
-- no-arbitrage rule) are checked on the whole candidate row and on the whole catalog.
local function validField(field, value)
    if field == "qty" then return isInt(value, 1, Shop.QTY_MAX) end
    if field == "buybackSchedule" or field == "restockSchedule" then return type(value) == "string" end
    if field == "dailyCap" or field == "perPlayerCap" or field == "buybackCap" then return isInt(value, 0, Shop.CAP_MAX) end
    if field == "dailyCapScope" then return value == "player" or value == "global" or value == "lifetime" end
    if field == "enabled" then return type(value) == "boolean" end
    if field == "category" then
        return type(value) == "string" and value ~= "" and #value <= Shop.CATEGORY_MAX
            and string.find(value, "%c") == nil
    end
    if field == "name" then
        return type(value) == "string" and #value <= Shop.NAME_MAX and string.find(value, "%c") == nil
    end
    return false
end

-- Row failures an edit answers with in full: the panel words the code and its facts. Any other
-- one is a value its own form would not have sent.
local TOLD = { name_not_shown = true, invalid_schedule = true, needs_global = true }

local function isQuoteField(field)
    for _, f in ipairs(Shop.QUOTE_FIELDS) do
        if f == field then return true end
    end
    return false
end

-- Every field a live `add` is allowed to carry: the two that are fixed once the row exists, the
-- ones an existing row may be patched with, and the nested quotes. The retired flat shape
-- (price / bidPrice / buyback at the top level) is deliberately absent, so an old-shaped command
-- is named as an unknown field instead of being normalised behind the admin's back: that
-- normalisation belongs to the catalog read boundary alone, where there is no newer shape to
-- confuse it with. Returns nil on success, or the error code plus extra.
local function unknownAddField(raw)
    for name in pairs(raw) do
        local known = name == "id" or name == "item" or name == "prices"
        if not known then
            for _, f in ipairs(Shop.UPDATE_FIELDS) do
                if f == name then known = true; break end
            end
        end
        if not known then return "unknown_field", { field = tostring(name) } end
    end
    if raw.prices ~= nil then
        if type(raw.prices) ~= "table" then return "invalid_args", { field = "prices" } end
        for currency, leaves in pairs(raw.prices) do
            if not L.isCurrency(currency) then
                return "unknown_currency", { field = "prices", currency = tostring(currency) }
            end
            if type(leaves) ~= "table" then
                return "invalid_args", { field = "prices." .. currency, currency = currency }
            end
            for leaf in pairs(leaves) do
                if not isQuoteField(leaf) then
                    return "unknown_field",
                        { field = "prices." .. currency .. "." .. tostring(leaf), currency = currency }
                end
            end
        end
    end
    return nil
end

local function validQuoteField(field, value)
    if field == "price" then return isInt(value, 1, Shop.PRICE_MAX) end
    if field == "bidPrice" then return isInt(value, 0, Shop.PRICE_MAX) end
    if field == "enabled" or field == "buyback" then return type(value) == "boolean" end
    return false
end

-- fields.prices = { [currency] = { leaf = value } } -> the validated per-currency leaf patch.
-- Only the leaves that are there are touched; a currency that is not named is not touched, and
-- a `false` or a `0` is a value like any other. Returns patch, count or nil, error, extra.
local function quotePatchOf(prices)
    if type(prices) ~= "table" then return nil, "invalid_args", { field = "prices" } end
    local patch, currencies = {}, 0
    for currency, leaves in pairs(prices) do
        if not L.isCurrency(currency) then
            return nil, "unknown_currency", { field = "prices", currency = tostring(currency) }
        end
        if type(leaves) ~= "table" then
            return nil, "invalid_args", { field = "prices." .. currency, currency = currency }
        end
        local one, n = {}, 0
        for leaf, value in pairs(leaves) do
            local name = "prices." .. currency .. "." .. tostring(leaf)
            if not isQuoteField(leaf) then
                return nil, "unknown_field", { field = name, currency = currency }
            end
            if not validQuoteField(leaf, value) then
                return nil, "invalid_args", { field = name, currency = currency }
            end
            one[leaf] = value
            n = n + 1
        end
        if n == 0 then return nil, "invalid_args", { field = "prices." .. currency, currency = currency } end
        patch[currency] = one
        currencies = currencies + 1
    end
    if currencies == 0 then return nil, "invalid_args", { field = "prices" } end
    return patch, currencies
end

local function copySku(row)
    local copy = {}
    for k, v in pairs(row) do copy[k] = v end
    local prices = {}
    for currency, q in pairs(row.prices or {}) do
        prices[currency] = { price = q.price, bidPrice = q.bidPrice, enabled = q.enabled, buyback = q.buyback }
    end
    copy.prices = prices
    return copy
end

-- ids = a bounded list of unique existing SKU ids; fields = the patch to apply to every one of
-- them (only the fields the admin actually changed - a field that is not there is not touched on
-- any row). id and item of an existing row are never changed; qty and category are.
--
-- Every row is validated first, then one expectedRevision + on-disk hash check, one write, one
-- read-back, one audit pass and one pushAll: a refused row leaves the file exactly as it was and
-- nothing is audited or pushed. Refused with catalog_stale when the file on disk no longer
-- matches what was loaded (a hand edit the panel would otherwise overwrite) or when
-- expectedRevision is not the loaded one (the server takes a hand edit in by itself, S.watchFile; reload does it at once). Daily usage is never cleared here - a
-- qty change does not hand anyone their cap back, and it does not touch a letter already sent.
-- Returns ok, error, extra. A bad value or a candidate row that no longer parses is the same
-- invalid_args a single edit has always answered, with extra.field / extra.id / extra.currency
-- so the panel can point at the offending column or row (a nested leaf is named
-- "prices.<currency>.<leaf>"); a field the schema does not know is unknown_field and a repeated
-- id is duplicate_id (both are caller bugs, not admin input). A patch that would let someone buy
-- and sell their way to free money is arbitrage_rejected, naming both quotes. On success extra
-- carries { count = SKUs changed, changes = field changes written }.
function Shop.updateMany(ids, fields, actor, reason, expectedRevision)
    if type(ids) ~= "table" or type(fields) ~= "table" then return false, "invalid_args" end
    local n = #ids
    if n < 1 or n > Shop.MAX_SKUS or EC.countKeys(ids) ~= n then return false, "invalid_args" end
    local patch, known = {}, 0
    for _, f in ipairs(Shop.UPDATE_FIELDS) do
        if fields[f] ~= nil then
            if not validField(f, fields[f]) then return false, "invalid_args", { field = f } end
            patch[f] = fields[f]
            known = known + 1
        end
    end
    local times, byCap
    if fields.buybackTimes ~= nil then
        if fields.buybackTimes ~= "" then
            if fields.buybackCap ~= nil then return false, "invalid_args", { field = "buybackTimes" } end
            if B.random(fields.buybackTimes) then
                patch.buybackSchedule = fields.buybackTimes
            else
                times = B.times(fields.buybackTimes)
                if not times then return false, "invalid_args", { field = "buybackTimes" } end
                byCap = {}
            end
        end
        if fields.buybackSchedule ~= nil then return false, "invalid_args", { field = "buybackSchedule" } end
        known = known + 1
    end
    local quotePatch = nil
    if fields.prices ~= nil then
        local built, err, extra = quotePatchOf(fields.prices)
        if not built then return false, err, extra end
        quotePatch = built
        known = known + 1
    end
    if known ~= EC.countKeys(fields) then
        for k in pairs(fields) do
            if k ~= "prices" and k ~= "buybackTimes" and patch[k] == nil then
                return false, "unknown_field", { field = tostring(k) }
            end
        end
        return false, "invalid_args"
    end
    if known == 0 then return false, "invalid_args" end
    local rows, seen, changes, touched = {}, {}, {}, 0
    local schedules = {}
    for i = 1, n do
        local id = ids[i]
        if not validId(id) then return false, "invalid_args", { id = tostring(id) } end
        if seen[id] then return false, "duplicate_id", { id = id } end
        seen[id] = true
        local row = file.byId[id]
        if not row then return false, "unknown_sku", { id = id } end
        if times then
            local cap = row.buybackCap
            if cap < #times then return false, "invalid_args", { id = id, field = "buybackTimes" } end
            byCap[cap] = byCap[cap] or B.distribute(times, cap)
            patch.buybackSchedule = byCap[cap]
        elseif fields.buybackTimes == "" then
            patch.buybackSchedule = ""
        end
        local patched, dirty = copySku(row), false
        for f, v in pairs(patch) do
            -- an empty name is "no name": the row ends up exactly like one that never had one
            local after = v
            if (f == "name" or f == "buybackSchedule" or f == "restockSchedule") and v == "" then after = nil end
            if after ~= row[f] then
                -- nobody can tell whether an item that is not here shows a name (EC.hidesItemName):
                -- one that does not would take the whole file down when it comes back
                if f == "name" and after ~= nil and row.missing then
                    return false, "invalid_args", { code = "item_missing", field = f, id = id }
                end
                patched[f] = after
                -- schedules, and the daily total a restock hides, stay out of the shared audit ring
                changes[#changes + 1] = { id = id, field = f, before = row[f], after = v,
                    private = f == "buybackSchedule" or f == "restockSchedule"
                        or (f == "dailyCap" and (row.restock ~= nil or (patch.restockSchedule or "") ~= "")) }
                dirty = true
            end
        end
        for currency, leaves in pairs(quotePatch or {}) do
            local before = row.prices[currency]
            if not before and leaves.price == nil then
                -- a new quote is created by naming its price; the flags alone would price it at
                -- nothing, and nothing is not a price
                return false, "invalid_args", { id = id, field = "prices." .. currency .. ".price", currency = currency }
            end
            local quote = patched.prices[currency]
            if not quote then
                quote = { price = leaves.price, bidPrice = 0, enabled = true, buyback = false }
                patched.prices[currency] = quote
            end
            for _, leaf in ipairs(Shop.QUOTE_FIELDS) do
                local v = leaves[leaf]
                if v ~= nil then
                    local was = before and before[leaf] or nil
                    if v ~= was then
                        quote[leaf] = v
                        changes[#changes + 1] = { id = id, field = "prices." .. currency .. "." .. leaf,
                            before = was, after = v, currency = currency }
                        dirty = true
                    end
                end
            end
        end
        if dirty then
            -- the whole row must still parse: the file is re-read after the write and a row that
            -- fails there would take the entire catalog down
            local candidate, failure = validateSku(patched, id, schedules)
            if not candidate then
                return false, "invalid_args", failure and TOLD[failure.code] and failure or { id = id }
            end
            rows[id] = candidate
            touched = touched + 1
        end
    end
    if #changes == 0 then
        if not currentCatalog(expectedRevision) then return false, "catalog_stale" end
        return true, nil, { count = 0, changes = 0 }
    end
    local items = {}
    for i, current in ipairs(file.items) do items[i] = rows[current.id] or current end
    local conflict = arbitrage(items)
    if conflict then return false, "arbitrage_rejected", conflict end
    local ok, err = commitCatalog(items, expectedRevision)
    if not ok then return false, err end
    for _, c in ipairs(changes) do
        X.emit("admin.catalog", { sku = c.id, field = c.field, before = c.before, after = c.after,
            currency = c.currency, actor = actor, reason = reason })
        local audit = { action = "catalog", target = c.id, field = c.field, before = c.before, after = c.after,
            currency = c.currency, admin = actor, reason = reason }
        if c.private then
            audit.before, audit.after = nil, nil
            X.audit(audit, { before = c.before, after = c.after, hidden = true })
        else
            X.audit(audit)
        end
    end
    Shop.pushAll()
    return true, nil, { count = touched, changes = #changes }
end

-- One SKU through the same core: there is no second write path.
function Shop.update(id, fields, actor, reason, expectedRevision)
    if type(id) ~= "string" then return false, "invalid_args" end
    return Shop.updateMany({ id }, fields, actor, reason, expectedRevision)
end

-- Every quoted currency of a new row, in currency order, as facts for the audit line (the panel
-- words them): { { currency, price, bidPrice }, ... }.
local function quotesOf(sku)
    local out = {}
    for _, currency in ipairs(EC.CURRENCY_ORDER) do
        local q = sku.prices[currency]
        if q then out[#out + 1] = { currency = currency, price = q.price, bidPrice = q.bidPrice } end
    end
    return out
end

-- raw = { id, item, name?, qty?, category?, dailyCap?, dailyCapScope?, perPlayerCap?, restockSchedule?,
-- enabled?, buybackCap?, buybackSchedule?,
-- prices = { [currency] = { price, bidPrice?, enabled?, buyback? } } }: one new row appended to
-- the file. The item is whatever the server's own ScriptManager knows (a mod item is as good as
-- a Base one, the client's list is never trusted); a currency is on offer only if the row quotes
-- it. Nothing is audited or pushed unless the file on disk carries the new row. The whole shape
-- is checked before anything else: a field the schema does not know - the retired flat price
-- among them - refuses the row instead of being dropped and committing the rest. The catalog may
-- grow to Shop.maxItems(). Returns ok, err (duplicate_sku, catalog_full, unknown_item,
-- unknown_field, unknown_currency, invalid_args, arbitrage_rejected, catalog_stale,
-- file_write_failed), extra.
function Shop.add(raw, actor, reason, expectedRevision)
    if type(raw) ~= "table" or not validId(raw.id) then return false, "invalid_args" end
    if file.byId[raw.id] then return false, "duplicate_sku" end
    if #file.items >= Shop.maxItems() then return false, "catalog_full" end
    local badField, badExtra = unknownAddField(raw)
    if badField then return false, badField, badExtra end
    if not itemExists(raw.item) then return false, "unknown_item" end
    local sku, failure = validateSku(raw, raw.id, nil)
    if not sku then
        return false, "invalid_args", failure and TOLD[failure.code] and failure or nil
    end
    local items = {}
    for i, current in ipairs(file.items) do items[i] = current end
    items[#items + 1] = sku
    local conflict = arbitrage(items)
    if conflict then return false, "arbitrage_rejected", conflict end
    local ok, err = commitCatalog(items, expectedRevision)
    if not ok then return false, err end
    local quotes = quotesOf(sku)
    X.emit("admin.catalog", { sku = sku.id, field = "add", item = sku.item, name = sku.name, qty = sku.qty,
        quotes = quotes, actor = actor, reason = reason, buybackSchedule = sku.buybackSchedule,
        restockSchedule = sku.restockSchedule })
    X.audit({ action = "catalog", target = sku.id, field = "add", item = sku.item, name = sku.name, qty = sku.qty,
        quotes = quotes, admin = actor, reason = reason },
        { buybackSchedule = sku.buybackSchedule, restockSchedule = sku.restockSchedule })
    Shop.pushAll()
    return true
end

-- ids = a bounded list of unique existing SKU ids, taken out of the file in one write. Every id is
-- checked first: one unknown or repeated id refuses the whole list and the file is not touched;
-- the disk-hash and expectedRevision guard is the one every edit passes (catalog_stale).
-- Nothing else the shop keeps is touched. The day and lifetime counters stay keyed by the id, so
-- a row added back under the same id goes on counting from them (removing is never a way to hand
-- out a fresh limit); a letter already sent carries the item, not the row; a resend of a settled
-- purchase or sale is answered from the ledger before the catalog is read; a buyback repaid
-- after a rollback carries its own price (restoreFromPending). Taking quotes away can only raise
-- an item's cheapest ask and lower its best bid, so a removal never opens an arbitrage loop; the
-- read-back parses the whole file again regardless. Each removed row is audited with its own
-- catalog line as `before`: pasted back into catalog.json and reloaded, it is that row again.
-- Returns ok, err (invalid_args, duplicate_id, unknown_sku, catalog_stale, file_write_failed),
-- extra ({ id } naming a refused id, or { count } on success).
function Shop.remove(ids, actor, reason, expectedRevision)
    if type(ids) ~= "table" then return false, "invalid_args" end
    local n = #ids
    if n < 1 or n > Shop.MAX_SKUS or EC.countKeys(ids) ~= n then return false, "invalid_args" end
    local drop = {}
    for i = 1, n do
        local id = ids[i]
        if not validId(id) then return false, "invalid_args", { id = tostring(id) } end
        if drop[id] then return false, "duplicate_id", { id = id } end
        if not file.byId[id] then return false, "unknown_sku", { id = id } end
        drop[id] = true
    end
    local items, gone = {}, {}
    for _, row in ipairs(file.items) do
        if drop[row.id] then gone[#gone + 1] = row else items[#items + 1] = row end
    end
    local ok, err = commitCatalog(items, expectedRevision)
    if not ok then return false, err end
    for _, row in ipairs(gone) do
        local line = EC.jsonEncode(rowDocument(row))
        X.emit("admin.catalog", { sku = row.id, field = "remove", before = line, actor = actor, reason = reason })
        local audit = { action = "catalog", target = row.id, field = "remove", admin = actor, reason = reason }
        local private = row.schedule or row.restock
        if not private then audit.before = line end
        X.audit(audit, private and { before = line, hidden = true })
    end
    Shop.pushAll()
    return true, nil, { count = #gone }
end

-- Returns ok, error code, failure (see loadCatalog). A hand-edited file that would open an
-- arbitrage loop is refused with the same arbitrage_rejected code an admin edit answers with,
-- and the live catalog (revision included) is left exactly as it was. The audit carries facts
-- only: ok, the row count and the revisions before and after, or the same errorCode/errorDetail
-- pair the file status carries.
local function reloadWith(actor, load, text)
    local from, paused = file.hash, file.paused
    local ok, code, failure = load(text)
    local count = ok and file.count or nil
    X.emit("admin.catalog", { field = "reload", after = count, errorCode = code, errorDetail = failure, actor = actor })
    X.audit({ action = "catalog", target = "file", field = "reload", ok = ok, count = count,
        from = from, to = ok and file.hash or nil,
        errorCode = code, errorDetail = failure, admin = actor })
    -- the same catalog again (a broken file put back as it was) is nothing new to anyone, unless
    -- an item it names came or went
    if ok and (file.hash ~= from or file.paused ~= paused) then Shop.pushAll() end
    return ok, code, failure
end

function Shop.reload(actor)
    return reloadWith(actor, Shop.load)
end

S.watchFile(Shop.FILE, readFile, function() return file.seen end,
    function(text) reloadWith(Shop.FILE_ACTOR, loadCatalog, text) end)

-- ---------- request identity ----------

-- A resend is answered from the ledger's own record of the first attempt. `order` is what this
-- request is - the SKU, the currency, the count, and for a sale the exact batch of items it
-- hands over. Every key of it must match what the first attempt recorded, or the id is being
-- reused for a different order and is refused instead of being answered with the result of the
-- first one (spec contract 12). The reply always names what was recorded, never the resend's guess.
local function priorOrder(requestId, order)
    local prior = L.priorResult(requestId)
    if not prior then return nil end
    local meta = prior.meta or {}
    for key, value in pairs(order) do
        if meta[key] ~= value then
            return { ok = false, error = "request_conflict", currency = meta.currency, sku = meta.sku, count = meta.count }
        end
    end
    return { ok = prior.ok, txId = prior.txId, duplicate = true, error = prior.error,
        currency = meta.currency, total = meta.total, count = meta.count }
end

-- ---------- purchase ----------

-- args = { id, count, currency, revision, acceptMail, requestId }. All-or-nothing; nothing moves
-- unless every check passes. The currency is the player's choice and is never substituted: the
-- SKU must quote it, the quote must be on, and the money moves in exactly that currency. The
-- letter is prepared (built and weighed) before the debit, so the capacity answer is the one
-- that holds at settlement: it does not fit and the client has not confirmed the mailbox ->
-- mail_confirmation_required, zero debit and zero mailbox entry. With acceptMail = true the
-- purchase is parked in the mailbox instead of being pushed into a full backpack, and the
-- prepared objects are handed straight over when it does fit (never built twice). A letter that
-- is too heavy as a whole is claimed later by count; a single unit heavier than the empty backpack
-- is refused before the debit (unit_too_heavy) - unless it is a heavy item, which is carried in
-- both hands one per claim and never by the backpack (M.prepare `heavy`).
function Shop.buy(player, args)
    local username = S.principal(player)
    if not username then return { ok = false, error = "forbidden" } end
    if type(args) ~= "table" or not validId(args.id) or type(args.requestId) ~= "string" or args.requestId == "" or #args.requestId > 96 then
        return { ok = false, error = "invalid_args" }
    end
    if args.acceptMail ~= nil and type(args.acceptMail) ~= "boolean" then return { ok = false, error = "invalid_args" } end
    if type(args.currency) ~= "string" or args.currency == "" then return { ok = false, error = "invalid_args" } end
    -- the shape is checked against the hard ceiling, the host's limit only once a resend has been
    -- answered: lowering ShopMaxPerOrder must not turn a paid order's resend into a refusal
    local count = args.count == nil and 1 or args.count
    if not isInt(count, 1, Shop.COUNT_MAX) then return { ok = false, error = "invalid_args" } end
    -- the whole namespaced key is what the ledger will store: it is checked here, before any
    -- money or item moves, so a long account name plus a long client id cannot end in a
    -- completed purchase with no idempotency record (report CORE-M2)
    local requestId = "shop:" .. username .. ":" .. args.requestId
    if not L.validRequestKey(requestId) then return { ok = false, error = "request_too_long" } end
    -- the confirmed revision is part of the order: a purchase confirmed against another catalog
    -- is another business intent, not a resend of this one (report CORE-M1)
    local prior = priorOrder(requestId, { sku = args.id, currency = args.currency, count = count,
        revision = args.revision })
    if prior then return prior end
    local sku = Shop.sku(args.id)
    if not sku or not sku.enabled then return { ok = false, error = "unknown_sku" } end
    local currency = args.currency
    local quote, qerr = Shop.quote(sku, currency, "buy")
    if not quote then return { ok = false, error = qerr, currency = currency } end
    if args.revision ~= Shop.revision() then return { ok = false, error = "catalog_changed" } end
    if not T.near(player) then return { ok = false, error = "not_at_terminal" } end
    if L.isFrozen(username) then return { ok = false, error = "account_frozen" } end
    if count > Shop.countMax() or sku.qty * count > Shop.ITEMS_PER_BUY_MAX then
        return { ok = false, error = "too_many_items" }
    end
    local ms = EC.now()
    local day = R.dayKey(ms)
    local base = file.byId[sku.id]
    local used, left, rs, mine = saleState(base, username, ms)
    if base.perPlayerCap > 0 and mine + count > base.perPlayerCap then
        return { ok = false, error = "player_cap" }
    end
    if left and count > left then
        return { ok = false, error = rs == B.RANDOM_MORE and "restock_wait"
            or sku.dailyCapScope == "lifetime" and "lifetime_cap" or "daily_cap" }
    end
    if not M.hasFreeSlot(username) then return { ok = false, error = "mailbox_full" } end
    local total = quote.price * count
    if L.getBalance(username, currency).available < total then
        return { ok = false, error = "insufficient_funds", currency = currency, total = total }
    end
    -- a named row's letter is a new item that only carries that name (Codec.rebuild `fresh`);
    -- a row without one is plain instanceItem, exactly as before
    local snapshot = sku.name and { type = sku.item, name = sku.name, fresh = true } or nil
    local prepared, perr = M.prepare(player, { item = sku.item, qty = sku.qty * count, snapshot = snapshot })
    if not prepared then return { ok = false, error = perr or "item_unavailable" } end
    -- a unit heavier than this backpack can hold even empty could only ever wait in a letter
    -- nobody can claim: refused here, before the debit, with the two numbers that say why
    local room = M.roomFields({}, player, prepared.unitWeight)
    if not prepared.heavy and room.capacity ~= nil and prepared.unitWeight > room.capacity then
        return { ok = false, error = "unit_too_heavy", item = sku.item, unitWeight = prepared.unitWeight,
            capacity = room.capacity, total = total, currency = currency }
    end
    if not prepared.fits and args.acceptMail ~= true then
        return { ok = false, error = "mail_confirmation_required", willMail = true, item = sku.item,
            qty = prepared.qty, totalWeight = prepared.totalWeight, total = total, currency = currency, heavy = prepared.heavy }
    end
    if S.principal(player) ~= username then
        return { ok = false, error = "forbidden" }
    end
    local res = L.debit(username, currency, total, Shop.BURN_ACCOUNT, {
        kind = "shop_buy", requestId = requestId, reasonCode = "shop_buy",
        idemMeta = { sku = sku.id, currency = currency, count = count, total = total,
            revision = args.revision },
        payload = { sku = sku.id, item = sku.item, qty = sku.qty * count, count = count,
            unitPrice = quote.price, currency = currency },
    })
    if not res.ok then return { ok = false, error = res.error, currency = currency } end
    local lifetimeUsed = noteBuy(day, username, sku.id, count)
    local entry = M.add(username, { kind = "shop", item = sku.item, qty = sku.qty * count, txId = res.txId,
        price = total, currency = currency, snapshot = snapshot })
    X.emit("shop.purchase", {
        username = username, sku = sku.id, item = sku.item, qty = sku.qty * count, count = count,
        total = total, currency = currency, txId = res.txId, mailId = entry.id,
        capScope = sku.dailyCapScope, cap = sku.dailyCap, usedAfter = used + count, lifetimeUsed = lifetimeUsed,
    })
    if mine and (left or base.perPlayerCap > 0) then
        pushStock(sku.id, left and left - count, username, mine + count)
    end
    local out = {
        ok = true, txId = res.txId, mailId = entry.id, item = sku.item, qty = sku.qty * count, count = count,
        total = total, currency = currency, unitPrice = quote.price,
        balance = L.getBalance(username, currency).available,
    }
    if prepared.fits then
        -- delivered/deliveryError plus the item counts: a handover that only settled part of
        -- the letter says so in deliveredQty/remainingQty instead of reading as a total loss
        M.deliveryFields(out, M.claim(player, entry.id, prepared), sku.qty * count)
    else
        -- the client asked for the mailbox: park it there instead of a failed handover
        M.deliveryFields(out, nil, sku.qty * count)
        out.mailed = true
    end
    if left and not mine then
        -- a cap of the wallet's own moves nobody else's row: its other logins get their list again (the
        -- buyer reads after the reply), once the letter is settled: the list counts the letters too
        S.forEachOnline(function(p, account) if account == username and p ~= player then pushList(p, account, ms) end end)
    end
    return out
end

-- ---------- buyback (stage G) ----------

-- One snapshot (the first copy's) stands for a sold lot in the pending record a rollback returns
-- the goods from. What every new copy rolls for itself is left out of the "new" comparison
-- (Codec.isCanonical), so copies that rolled differently would all come back as the first one's:
-- a plain map's region, the channel a radio is tuned to and the channels it has saved, the parts a
-- weapon fitted itself (a skateboard's deck). A lot is copies with the same key.
local function rolledKey(item)
    local s = S.Codec.snapshot(item)
    return EC.jsonEncode({ s.mapId or false, s.presets or false, type(s.device) == "table" and s.device.channel or false,
        s.parts or false })
end

-- args = { id, itemIds, currency, revision, requestId }: itemIds are canonical copies of the
-- SKU's item from the top level of the backpack, a whole number of SKU units (qty each). The
-- player is paid the chosen currency's bidPrice per unit; the items are destroyed. Order of
-- checks mirrors Mk.list, then the three phases: pending in the player's own save -> items leave
-- the backpack -> mint (same tick). The currency is fixed into the pending record, so a
-- rollback repays in the very currency the sale was made in.
function Shop.sell(player, args)
    -- the account is paid; the recovery record (receipt, pending out) belongs to this login's save
    local username, login = S.principal(player), S.login(player)
    if type(args) ~= "table" or not validId(args.id) or type(args.requestId) ~= "string" or args.requestId == "" or #args.requestId > 96 then
        return { ok = false, error = "invalid_args" }
    end
    if type(args.currency) ~= "string" or args.currency == "" then return { ok = false, error = "invalid_args" } end
    local ids = args.itemIds
    if type(ids) ~= "table" or #ids < 1 or #ids > Shop.ITEMS_PER_BUY_MAX then return { ok = false, error = "invalid_args" } end
    local seen = {}
    for _, id in ipairs(ids) do
        if not isInt(id, -2147483648, 2147483647) or seen[id] then return { ok = false, error = "invalid_args" } end
        seen[id] = true
    end
    -- The recorded result is looked up by what this request immutably is - the SKU, the
    -- currency, the exact items and the catalog revision the player confirmed - before anything
    -- is read from the live catalog at all. The row itself is part of that: an admin who removes
    -- the SKU and reloads between the sale and its resend must not turn a paid operation into
    -- unknown_sku, which would leave the player with no id, no currency and no result to confirm
    -- (report FINAL-LEDGER-2). The count and the amount of the original are answered from the
    -- record, never recomputed.
    local requestId = "sell:" .. username .. ":" .. args.requestId
    if not L.validRequestKey(requestId) then return { ok = false, error = "request_too_long" } end
    local batch = L.batchKey(ids, Shop.ITEMS_PER_BUY_MAX)
    if batch == nil then return { ok = false, error = "invalid_args" } end
    local prior = priorOrder(requestId, { sku = args.id, currency = args.currency, items = batch,
        revision = args.revision })
    if prior then return prior end
    -- a new request: now the live catalog decides whether this row is here and how many shares
    -- this pile is. sku.enabled is the sale switch only: a row taken off the shelf can still be
    -- bought back if its quote says so (spec contract 2).
    local sku = Shop.sku(args.id)
    if not sku then return { ok = false, error = "unknown_sku" } end
    if #ids % sku.qty ~= 0 then return { ok = false, error = "invalid_args" } end
    local count = math.floor(#ids / sku.qty)
    if not Shop.buybackEnabled() then return { ok = false, error = "buyback_disabled" } end
    local currency = args.currency
    local quote, qerr = Shop.quote(sku, currency, "sell")
    if not quote then return { ok = false, error = qerr, currency = currency } end
    if args.revision ~= Shop.revision() then return { ok = false, error = "catalog_changed" } end
    if count > Shop.countMax() then return { ok = false, error = "too_many_items" } end
    if not T.near(player) then return { ok = false, error = "not_at_terminal" } end
    if L.isFrozen(username) then return { ok = false, error = "account_frozen" } end
    local ms = EC.now()
    local room = Shop.buybackRoom(username, sku.id, ms, currency)
    local total = quote.bidPrice * count
    -- Another release today cannot replenish a daily coin budget.
    if total > room.account then return { ok = false, error = "buyback_cap_account", remaining = room.account, currency = currency } end
    if total > room.server then return { ok = false, error = "buyback_cap_server", remaining = room.server, currency = currency } end
    if room.sku ~= nil and count > room.sku then return { ok = false, error = "buyback_cap_sku", remaining = room.sku } end
    if L.getBalance(username, currency).available + total > L.currency(currency).balanceMax then
        return { ok = false, error = "balance_cap", currency = currency }
    end
    local inv = player:getInventory()
    if not inv then return { ok = false, error = "item_not_found" } end
    local Codec = S.Codec
    -- a type another mod blocked (Codec.blockItemType) is never bought back, whatever its state,
    -- and neither is a unique one (Codec.registerUniqueItemType: each copy is a different thing)
    if Codec.blockedTypes[sku.item] then return { ok = false, error = "blocked" } end
    if Codec.uniqueTypes[sku.item] then return { ok = false, error = "unique" } end
    local items = {}
    for _, id in ipairs(ids) do
        local item = M.findTopLevel(inv, id)
        if not item then return { ok = false, error = "item_not_found" } end
        -- nor one with such a part fitted on it (Codec.carriedRefusal)
        local partRule = Codec.carriedRefusal(item)
        if partRule then return { ok = false, error = partRule } end
        local pass, reason = Codec.stateCheck(item)
        if not pass then return { ok = false, error = reason } end
        local new, why = Codec.isCanonical(item, sku.item, sku.name)
        if not new then return { ok = false, error = "not_canonical", reason = why } end
        items[#items + 1] = item
    end
    -- one lot: copies that rolled something else than the first are sold apart (rolledKey)
    local lotKey = rolledKey(items[1])
    for i = 2, #items do
        if rolledKey(items[i]) ~= lotKey then return { ok = false, error = "mixed_items" } end
    end
    local snapshot = Codec.snapshot(items[1])

    local id = S.newId()
    local _, seq = EC.parseId(id)
    -- phase 1: the player's own save records the sale and the exact origin of every unit before
    -- anything leaves the backpack. A refusal here destroys nothing and mints nothing. The
    -- ledger key of the mint is recorded with it: that receipt, not the age of the stamp, is
    -- what tells a later login whether this sale was ever paid, and the currency is recorded
    -- with it so the repayment cannot land in another one.
    local rec = { itemId = ids[1], itemIds = ids, qty = #ids, lotQty = #ids, snapshot = snapshot, kind = "buyback",
        sku = sku.id, price = total, unitPrice = quote.bidPrice, unitQty = sku.qty, count = count,
        currency = currency, tradeSchema = L.TRADE_SCHEMA,
        txRequestId = requestId, seq = seq, epoch = md.meta.epoch, at = ms }
    local began, beginErr, beginDetail = M.beginOut(player, id, items, rec)
    if not began then
        return { ok = false, error = beginErr, recovery = M.recoveryStatus(login),
            recoveryDetail = beginDetail }
    end
    -- phase 2: the items are destroyed
    local taken, takeError = M.takeOut(player, id, items)
    if not taken then return { ok = false, error = takeError, recovery = M.recoveryStatus(login) } end
    -- phase 3: the mint (same tick). pending stays until reconcile clears it.
    local res = L.credit(username, currency, total, Shop.MINT_ACCOUNT, {
        kind = "shop_sell", requestId = requestId, reasonCode = "shop_sell",
        idemMeta = { sku = sku.id, currency = currency, count = count, total = total, items = batch,
            revision = args.revision },
        payload = { sku = sku.id, item = sku.item, qty = #ids, count = count, unitPrice = quote.bidPrice,
            currency = currency, buybackId = id },
    })
    if not res.ok then
        -- everything was checked above; only a ledger-level refusal lands here (frozen
        -- mid-tick). The very objects that left the backpack go back into it: nothing is
        -- rebuilt from the snapshot, so a refused mint cannot leave a copy behind.
        local returned = M.abortOut(player, id, items)
        return { ok = false, error = returned and res.error or "recovery_pending", recovery = M.recoveryStatus(login) }
    end
    -- the world side is committed: the transfer receipt consumes those units exactly once
    local recorded, recordError = M.finishOut(login, id, rec, "buyback", res.txId)
    if not recorded then error("buyback receipt invariant: " .. tostring(recordError)) end
    noteBuyback(ms, username, currency, sku.id, total, count)
    X.emit("shop.buyback", { username = username, buybackId = id, sku = sku.id, item = sku.item, qty = #ids, count = count, total = total, currency = currency, txId = res.txId })
    return {
        ok = true, txId = res.txId, item = sku.item, qty = #ids, count = count, total = total, currency = currency,
        unitPrice = quote.bidPrice, balance = L.getBalance(username, currency).available,
    }
end

-- Rule three row 4 for a buyback: the world rolled back below the mint while the player's save
-- already lost the items. Called by Mk.restoreFromPending; returns ok, info (ECMailbox writes
-- the transfer receipt and reads info.txId / info.mailId).
--
-- Only a whole lot is repaid here, and only at the price and in the currency its own record
-- carries: a lot whose units were not all accounted for is handed straight back, because
-- ECMailbox owns the decision of what to do with a part of a lot (it returns the valid
-- remainder) and two places deciding that would pay and return the same unit. A record with no
-- mint receipt key cannot be proved unpaid either, so it is handed back too rather than minted a
-- second time. A record whose currency cannot be proved is held: paying it in a guessed currency
-- would mint money the sale never earned. If the ledger refuses the repayment (balance cap), the
-- goods go back through the mailbox instead.
-- `login` is the login name whose save held the pending record; the repayment, its caps and a
-- returned letter are its account's.
function Shop.restoreFromPending(login, id, pend)
    local username = S.accountOf(login)
    -- only the server's own journal record repays a buyback (report CORE-H1)
    local Rec = S.Recovery
    if Rec == nil or type(Rec.isProven) ~= "function" or not Rec.isProven(pend) then
        return false, { reason = "proof_required", kind = "buyback" }
    end
    local qty = tonumber(pend.qty) or 0
    local lotQty = tonumber(pend.lotQty) or qty
    local unitPrice, unitQty = tonumber(pend.unitPrice) or 0, tonumber(pend.unitQty) or 0
    local unresolved = { reason = "buyback_unverified", sku = pend.sku, qty = qty, lotQty = lotQty, snapshot = pend.snapshot }
    if type(pend.txRequestId) ~= "string" or pend.txRequestId == "" then return false, unresolved end
    if qty < 1 or qty < lotQty then
        return false, { reason = "partial_lot", kind = "buyback", sku = pend.sku, item = pend.snapshot and pend.snapshot.type or nil,
            snapshot = pend.snapshot, qty = qty, lotQty = lotQty, unitPrice = unitPrice > 0 and unitPrice or nil,
            unitQty = unitQty > 0 and unitQty or nil, price = tonumber(pend.price) or nil }
    end
    -- the record reaching here is the server's own journal line (guarded above), so its
    -- currency is server evidence; a line that still cannot name one is held, not guessed
    local currency = L.normalizeRecord(pend, L.TRUST_SERVER)
    if currency == nil then
        return false, { reason = "currency_unknown", kind = "buyback", sku = pend.sku, qty = qty,
            lotQty = lotQty, snapshot = pend.snapshot }
    end
    -- The receipt, not today's catalog (possibly unavailable or edited), defines a lot.
    local count = unitQty > 0 and qty / unitQty or tonumber(pend.count)
    if not validId(pend.sku) or not isInt(count, 1, qty) then return false, unresolved end
    local total = unitPrice > 0 and unitPrice * count or (tonumber(pend.price) or 0)
    if total < 1 then return false, unresolved end
    local res = L.credit(username, currency, total, Shop.MINT_ACCOUNT, {
        kind = "shop_sell", requestId = "sellrestore:" .. id, reasonCode = "shop_sell_restore",
        payload = { sku = pend.sku, item = pend.snapshot and pend.snapshot.type or nil, qty = qty,
            count = count, unitPrice = unitPrice > 0 and unitPrice or nil,
            currency = currency, buybackId = id },
    })
    if res.ok then
        -- the repaid mint counts against today's caps like any other: the day buckets rolled
        -- back with the world too, so without this the player could sell a full cap on top
        noteBuyback(EC.now(), username, currency, pend.sku, total, count)
        X.emit("shop.buyback", { username = username, buybackId = id, sku = pend.sku, qty = qty, count = count,
            total = total, currency = currency, txId = res.txId, restored = true })
        return true, { reason = "buyback_paid", sku = pend.sku, qty = qty, count = count,
            unitPrice = unitPrice > 0 and unitPrice or nil, total = total, currency = currency, txId = res.txId }
    end
    if type(pend.snapshot) ~= "table" then return false, unresolved end
    local entry = M.add(username, { kind = "return", item = pend.snapshot.type, qty = qty, price = total,
        currency = currency, snapshot = pend.snapshot, listingId = id })
    X.emit("shop.buyback", { username = username, buybackId = id, sku = pend.sku, qty = qty, total = total, currency = currency, restored = true, returned = true, mailId = entry.id, error = res.error })
    return true, { reason = "buyback_returned", sku = pend.sku, qty = qty, currency = currency, mailId = entry.id, error = res.error }
end

-- args = { id, currency, requestId? }: what this player could sell for a SKU right now in that
-- currency - the ids of the canonical copies at the top level of the backpack (state-checked
-- too, so the dialog counts only what shop.sell would take), the currency's bid price and the
-- room available now - and, per reason, how many other copies of that item at the top level the
-- shop will not take (refused = { [reason] = count }: "blocked" for every copy of a type another
-- mod blocked, "unique" for every copy of a unique type, a Codec.stateCheck code, or not-new
-- reasons from Codec.isCanonical), so the dialog can say why instead of only counting what it
-- takes. `later` counts the copies the shop takes too, but not in one lot with the first
-- (rolledKey): they are not refused, they are the next sale.
-- id, currency and requestId are echoed so a late reply cannot be read as the answer to the
-- currency the player has since switched to.
function Shop.candidates(player, args)
    args = type(args) == "table" and args or {}
    local requested = type(args.currency) == "string" and args.currency or nil
    local sku = Shop.sku(args.id)
    if not sku then
        return { ok = false, error = "unknown_sku", id = type(args.id) == "string" and args.id or nil, currency = requested }
    end
    if requested == nil or requested == "" then return { ok = false, error = "invalid_args", id = sku.id } end
    local quote, qerr = Shop.quote(sku, requested, "sell")
    if not quote then return { ok = false, error = qerr, id = sku.id, currency = requested } end
    local Codec = S.Codec
    -- A read this server could not complete is not "the player owns nothing": an unreadable
    -- backpack, a container walk that threw, or an object whose engine id cannot be read all
    -- answer read_failed, with id / currency echoed so the dialog can retry the same question
    -- (report ER-09). A partial list is never dressed up as a complete one.
    local inv = player:getInventory()
    if not inv then
        EC.log("shop candidates: no inventory for " .. S.claimedName(player))
        return { ok = false, error = "read_failed", id = sku.id, currency = requested }
    end
    local ids, refused, lotKey, later = {}, {}, nil, 0
    local read = pcall(function()
        local items = inv:getItems()
        if items == nil then error("getItems gave no container") end
        for i = 0, items:size() - 1 do
            local item = items:get(i)
            if item == nil then error("container row " .. tostring(i) .. " is not readable") end
            if item:getFullType() == sku.item then
                local pass, reason = false, Codec.blockedTypes[sku.item] and "blocked" or (Codec.uniqueTypes[sku.item] and "unique")
                    or Codec.carriedRefusal(item)
                if not reason then pass, reason = Codec.stateCheck(item) end
                if pass then pass, reason = Codec.isCanonical(item, sku.item, sku.name) end
                if not pass then
                    refused[reason] = (refused[reason] or 0) + 1
                else
                    local key = rolledKey(item)
                    lotKey = lotKey or key
                    if key ~= lotKey then
                        later = later + 1
                    elseif #ids < Shop.ITEMS_PER_BUY_MAX then
                        local itemId = item:getID()
                        if itemId == nil then error("an item id is not readable") end
                        ids[#ids + 1] = itemId
                    end
                end
            end
        end
    end)
    if not read then
        EC.log("shop candidates inventory read failed for " .. S.claimedName(player))
        return { ok = false, error = "read_failed", id = sku.id, currency = requested }
    end
    local ms = EC.now()
    local room = Shop.buybackRoom(S.principal(player), sku.id, ms, requested)
    return {
        ok = true, id = sku.id, currency = requested, item = sku.item, itemIds = ids, count = #ids, refused = refused, later = later,
        unitQty = sku.qty, bidPrice = quote.bidPrice, revision = Shop.revision(),
        enabled = Shop.buybackEnabled(), accountRemaining = room.account, serverRemaining = room.server,
        buyback = Shop.buybackView(S.principal(player), ms, sku.id),
    }
end

-- ---------- commands ----------

S.handlers["shop.list"] = function(player, args)
    local snap = Shop.snapshot(S.principal(player), EC.now())
    snap.atTerminal = T.near(player)
    snap.unclaimed = M.unclaimed(S.principal(player))
    snap.requestId = type(args.requestId) == "string" and #args.requestId <= 96 and args.requestId or nil
    S.reply(player, "shop.list", stamp(snap, false))
end

S.handlers["shop.buy"] = function(player, args)
    local res, account = Shop.buy(player, args), S.principal(player)
    res.requestId = type(args) == "table" and args.requestId or nil
    res.revision = Shop.revision()
    res.remaining = nil
    if type(args) == "table" and validId(args.id) then
        local base = file.byId[args.id]
        if base then
            local used, left, _, mine = saleState(base, account, EC.now())
            res.used, res.remaining, res.mine = not mine and used or nil, left, mine
        end
    end
    res.unclaimed = M.unclaimed(account)
    S.reply(player, "shop.buy", res)
end

S.handlers["shop.candidates"] = function(player, args)
    local res = Shop.candidates(player, args)
    res.requestId = type(args) == "table" and type(args.requestId) == "string" and #args.requestId <= 96 and args.requestId or nil
    if res.ok then stamp(res, false) end
    S.reply(player, "shop.candidates", res)
end

S.handlers["shop.sell"] = function(player, args)
    local res = Shop.sell(player, args)
    res.requestId = type(args) == "table" and args.requestId or nil
    res.revision = Shop.revision()
    local id = type(args) == "table" and validId(args.id) and args.id or nil
    res.buyback = Shop.buybackView(S.principal(player), EC.now(), id)
    S.reply(player, "shop.sell", res)
end

function Shop.init(root)
    md = root
    drawKey, windowDay, latestMs = nil, nil, nil
    file.items, file.byId, file.count, file.hash, file.loadedAt, file.missing = {}, {}, 0, "0", 0, nil
    md.shopDaily = md.shopDaily or {}
    -- No history backfill: old day buckets are incomplete and event files may include rollbacks.
    md.shopLifetime = md.shopLifetime or {}
    md.shopBuyback = md.shopBuyback or {}
    totals.day, totals.byId = nil, nil
    local ok, err = Shop.load()
    EC.log("catalog: " .. (ok and (file.count .. " items") or ("error " .. tostring(err))))
end

S.Shop = Shop
S.onInit(Shop.init)
return Shop
