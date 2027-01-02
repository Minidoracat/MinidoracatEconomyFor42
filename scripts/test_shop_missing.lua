--[[
Goods whose item this server no longer has (the mod that brought it is not loaded), run by
scripts/smoke_harness.lua. The catalog row waits instead of taking the whole shop down, comes back by
itself, and no page takes money for a thing nobody can be handed. Files, money, ModData, letters and
commands go through the real modules, and the query other mods read through the real client. The book
shares its short name with a Base item: the engine answers for a gone "PackMod.Book" with "Base.Book"
(ScriptManager.getModule), and that one must never be sold or handed over in its place.
Every check counts toward EXPECTED_ASSERTIONS (MI-1..62).
]]

local ctx = ...
local check, fire, fakePlayer = ctx.check, ctx.fire, ctx.fakePlayer
local EC = MinidoracatEconomy
local S, L = EC.Server, EC.Ledger
local Shop, M, Mk, Au, Codec = S.Shop, S.Mailbox, S.Market, S.Auction, EC.Codec
local SV = SandboxVars.MinidoracatEconomy
local BOOK, FLASK = "PackMod.Book", "PackMod.Flask"
local PACK = { [BOOK] = { w = 0.3, cat = "SkillBook", main = "Literature" },
    [FLASK] = { w = 0.4, cat = "Food", main = "Normal", fluid = true, cap = 1 } }
local savedBook = knownItems["Base.Book"]
knownItems["Base.Book"] = { w = 0.3, cat = "Literature", main = "Literature" }
local saved = { bb = SV.ShopBuybackEnabled, acct = SV.ShopBuybackPerAccountDaily, srv = SV.ShopBuybackServerDaily,
    fee = SV.MarketListingFeePercent, tax = SV.MarketSalesTaxPercent }

local serial = 0
local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, value in pairs(v) do out[k] = copy(value) end
    return out
end
local function advance(ms) ctx.setNow(ctx.now() + ms) end
local function cmd(p, name, args)
    serial = serial + 1
    advance(700)
    args = args or {}
    args.requestId = args.requestId or ("sm-" .. serial)
    withCurrency(name, args)
    local sent = ctx.sent()
    local first = #sent + 1
    fire("OnClientCommand", EC.COMMAND_MODULE, name, p, args)
    for i = first, #sent do
        if sent[i].player == p and sent[i].command == name then return sent[i].args end
    end
    error("missing reply: " .. name)
end
local function pack(on)
    for fullType, def in pairs(PACK) do knownItems[fullType] = on and def or nil end
end
-- the same world and files after a server restart, with or without the pack
local function restart(withPack)
    local world = copy(ctx.store()[EC.MODDATA_KEY])
    pack(withPack)
    ctx.store()[EC.MODDATA_KEY] = world
    advance(1000)
    fire("OnServerStarted")
end
local function catalog(p, args)
    args.revision = Shop.revision()
    return cmd(p, "admin.catalog", args)
end
local function lineOf(id)
    for _, line in ipairs(ctx.files()[Shop.FILE].lines) do
        if string.find(line, '"id":"' .. id .. '"', 1, true) then return (string.gsub(line, ",$", "")) end
    end
    return nil
end
local function rowOf(res, id)
    for _, it in ipairs(res.items or {}) do if it.id == id then return it end end
    return {}
end
local function buy(p, id, currency, requestId, revision)
    return cmd(p, "shop.buy", { id = id, count = 1, currency = currency or "survivor", acceptMail = true,
        revision = revision or Shop.revision(), requestId = requestId })
end
local function bal(p, cur) return L.getBalance(p:getUsername(), cur or "survivor") end
local function give(p, fullType, n)
    local ids = {}
    for i = 1, n or 1 do
        local it = instanceItem(fullType)
        assert(p.inventory:AddItem(it) == it)
        ids[i] = it:getID()
    end
    return ids
end
local function letters(p, kind)
    local n, first = 0, nil
    for _, e in ipairs(M.list(p:getUsername())) do
        if e.kind == kind then n, first = n + 1, first or e end
    end
    return n, first
end

io.write("scenario MI: goods whose item is not on this server\n")
ctx.store()[EC.MODDATA_KEY] = nil
ctx.clearFiles()
ctx.clearSent()
pack(true)
SV.ShopBuybackEnabled, SV.ShopBuybackPerAccountDaily, SV.ShopBuybackServerDaily = true, 100000, 1000000
SV.MarketListingFeePercent, SV.MarketSalesTaxPercent = 0, 10
worldSprites = { ["100,200,0"] = "MinidoracatEconomy_terminal_0" }
advance(61000)
fire("OnServerStarted")
local boss, buyer, seller = fakePlayer("sm-admin"), fakePlayer("sm-buyer"), fakePlayer("sm-seller")
boss.role = "admin"
buyer.inventory, seller.inventory = fakeInventory(500), fakeInventory(500)
ctx.setOnline({ boss, buyer, seller })
assert(cmd(boss, "terminal.register", { x = 100, y = 200, z = 0, kind = "atm" }).ok)
for _, p in ipairs({ buyer, seller }) do
    for _, cur in ipairs({ "survivor", "cat" }) do
        assert(L.credit(p:getUsername(), cur, 5000, "SYSTEM_MINT", { requestId = "sm-" .. p:getUsername() .. cur, reasonCode = "test" }).ok)
    end
end
assert(cmd(boss, "admin.whitelist", { action = "set", fullType = BOOK, mode = "allow" }).ok)
assert(catalog(boss, { action = "add", id = "book", item = BOOK, name = "Midnight blue", category = "paint", dailyCap = 9,
    dailyCapScope = "global", perPlayerCap = 2, buybackCap = 20,
    prices = { survivor = { price = 120, bidPrice = 40, buyback = true }, cat = { price = 3 } } }).ok)
assert(catalog(boss, { action = "add", id = "flask", item = FLASK, prices = { survivor = { price = 50 } } }).ok)

-- ===== while the pack is there: one purchase, and one of everything that waits =====
local rev = Shop.revision()
local paid = buy(buyer, "book", "survivor", "sm-paid", rev)
assert(paid.ok and paid.delivered)
local bags = seller.inventory
seller.inventory = fakeInventory(0.1)
assert(buy(seller, "book").ok)
seller.inventory = bags
local _, mailed = letters(seller, "shop")
-- a letter from before snapshots, a listing, an auction with a standing bid and a buy order paid in books
local parked = M.add("sm-buyer", { kind = "shop", item = BOOK, qty = 1, price = 120, currency = "survivor" })
local listed = cmd(seller, "market.list", { itemIds = give(seller, BOOK), price = 90 })
local auction = cmd(seller, "auction.create", { itemIds = give(seller, BOOK), startPrice = 100, minutes = 120 })
local bid = cmd(buyer, "auction.bid", { auctionId = auction.auctionId, amount = 100 })
local order = cmd(buyer, "wanted.create", { item = "Base.Nails", qty = 1,
    options = { { kind = "item", itemIds = give(buyer, BOOK), perUnit = 1 } } })
local coinOrder = cmd(buyer, "wanted.create", { item = BOOK, qty = 1,
    options = { { kind = "coin", currency = "survivor", unitPrice = 70 } } })
local eitherOrder = cmd(seller, "wanted.create", { item = BOOK, alts = { "Base.Nails" }, qty = 1,
    options = { { kind = "coin", currency = "survivor", unitPrice = 30 } } })
assert(mailed ~= nil, "no letter")
assert(M.entryOf("sm-seller", mailed.id).snapshot ~= nil and eitherOrder.ok, tostring(eitherOrder.error))
assert(listed.ok and auction.ok and bid.ok, tostring(listed.error) .. tostring(auction.error) .. tostring(bid.error))
assert(order.ok and coinOrder.ok, tostring(order.error) .. tostring(coinOrder.error))
local bookLine, flaskLine = lineOf("book"), lineOf("flask")
local rows = #Shop.snapshot("sm-buyer", ctx.now()).items

-- ===== the pack is gone =====
restart(false)
local list = cmd(buyer, "shop.list")
check(#list.items == rows and rowOf(list, "bandage").id == "bandage" and Shop.fileStatus().errorCode == nil,
    "MI-1: a server started without the mod of one row still loads every other row")
check(buy(buyer, "bandage").ok == true, "MI-2: the other rows still sell")
local gone = rowOf(list, "book")
check(gone.missing == true and gone.item == BOOK and gone.prices ~= nil and gone.prices.survivor.price == 120
    and gone.mine == 1 and rowOf(list, "bandage").missing == nil,
    "MI-3: the row without its item stays in the list, marked, with its price and this player's count")
local admin = catalog(boss, { action = "list" })
check(rowOf(admin, "book").missing == true and admin.file.missing == 2,
    "MI-4: the administrator's list marks the row and counts them")

local before, held = bal(buyer).available, M.unclaimed("sm-buyer")
local noBuy, noCat = buy(buyer, "book"), buy(buyer, "book", "cat")
check(noBuy.ok == false and noBuy.error == "item_unavailable" and noCat.error == "item_unavailable"
    and bal(buyer).available == before and M.unclaimed("sm-buyer") == held,
    "MI-5: buying it is refused in every currency, nothing charged and no letter written")
local noSell = cmd(buyer, "shop.sell", { id = "book", itemIds = { 1 }, currency = "survivor", revision = Shop.revision() })
local noPick = cmd(buyer, "shop.candidates", { id = "book", currency = "survivor" })
check(noSell.error == "item_unavailable" and noPick.error == "item_unavailable" and bal(buyer).available == before,
    "MI-6: the shop does not buy it back either")
local again = buy(buyer, "book", "survivor", "sm-paid", rev)
check(again.ok == true and again.duplicate == true and bal(buyer).available == before,
    "MI-7: a purchase paid before is still answered as paid, once")

-- ===== edits while it is gone =====
local edit = catalog(boss, { action = "set", id = "bandage", prices = { survivor = { price = 15 } } })
check(edit.ok == true and lineOf("book") == bookLine and lineOf("flask") == flaskLine and rowOf(edit, "book").missing == true,
    "MI-8: editing another row writes the waiting rows back unchanged")
local reprice = catalog(boss, { action = "set", id = "book", prices = { survivor = { price = 130 } } })
check(reprice.ok == true and rowOf(reprice, "book").prices.survivor.price == 130 and rowOf(reprice, "book").missing == true,
    "MI-9: its own price can be edited while it waits")
bookLine = lineOf("book")
local noName = catalog(boss, { action = "set", id = "flask", name = "Red paint" })
local noNames = catalog(boss, { action = "batch", ids = { "bandage", "flask" }, fields = { name = "Red paint" } })
local sameName = catalog(boss, { action = "set", id = "book", name = "Midnight blue", category = "paint" })
check(noName.ok == false and noName.extra ~= nil and noName.extra.code == "item_missing" and noName.extra.id == "flask"
    and noNames.ok == false and lineOf("flask") == flaskLine and rowOf(noNames, "bandage").name == nil
    and sameName.ok == true and lineOf("book") == bookLine,
    "MI-10: a new name is refused while nobody can tell whether the item shows one, for the whole selection; the name it has stays")
local noAdd = catalog(boss, { action = "add", id = "book2", item = BOOK, prices = { survivor = { price = 5 } } })
check(noAdd.error == "unknown_item" and lineOf("book2") == nil, "MI-11: a new row still needs an item this server has")
local file = ctx.files()[Shop.FILE]
local text = copy(file.lines)
for i, line in ipairs(file.lines) do
    if string.find(line, '"id":"flask"', 1, true) then
        file.lines[i] = '{"id":"book3","item":"' .. BOOK .. '","prices":{"survivor":{"price":500,"bidPrice":200,"buyback":true}}},' .. line
    end
end
local loop = catalog(boss, { action = "reload" })
check(loop.error == "arbitrage_rejected", "MI-12: waiting rows still count in the free-money check, so the pack's return cannot open one")
file.lines = copy(text)
assert(catalog(boss, { action = "reload" }).ok)
file.lines[3] = string.gsub(file.lines[3], '"item":"[^"]+"', '"item":7')
local bad = catalog(boss, { action = "reload" })
check(bad.error == "catalog_invalid" and bad.detail ~= nil and bad.detail.code == "unknown_item" and bad.detail.item == nil, "MI-13: an item field that is no item name is still a broken file")
file.lines = copy(text)
assert(catalog(boss, { action = "reload" }).ok)

-- ===== letters, market, auction and buy orders while it is gone =====
local claim = cmd(buyer, "mail.claim", { mailId = parked.id })
local claims = cmd(seller, "mail.claimAll", { mailIds = { mailed.id } })
check(claim.ok == false and claim.error == "item_unavailable" and M.entryOf("sm-buyer", parked.id).state == "ready"
    and claims.ok == true and claims.results[1].error == "item_unavailable" and M.entryOf("sm-seller", mailed.id).state == "ready"
    and buyer.inventory.count("Base.Book") == 0 and seller.inventory.count("Base.Book") == 0,
    "MI-14: a letter with it cannot be opened yet and stays in the box, and nobody gets the Base item of the same name")
before = bal(buyer).available
local noDeal = cmd(buyer, "market.buy", { listingId = listed.listingId, price = 90, acceptMail = true })
check(noDeal.error == "item_unavailable" and bal(buyer).available == before and Mk.operationInfo(listed.listingId) ~= nil,
    "MI-15: a listing of it is not sold, nothing charged, and it stays listed")
local noBid = cmd(buyer, "auction.bid", { auctionId = auction.auctionId, amount = 200 })
check(noBid.error == "item_unavailable" and bal(buyer).available == before and bal(buyer).reserved == 170,
    "MI-16: nobody can bid on it, and nothing more is set aside")
local nails = give(seller, "Base.Nails")
local noFill = cmd(seller, "wanted.fill", { orderId = order.orderId, option = 1, itemIds = nails, acceptMail = true })
check(noFill.error == "item_unavailable" and seller.inventory.count("Base.Nails") == 1,
    "MI-17: an order paid with it takes nothing from the seller")
local noOrder = cmd(buyer, "wanted.create", { item = BOOK, qty = 1,
    options = { { kind = "coin", currency = "survivor", unitPrice = 10 } } })
check(noOrder.error == "unknown_item" and bal(buyer).available == before, "MI-18: no new order can ask for it")
local raise = cmd(buyer, "wanted.raise", { orderId = coinOrder.orderId, option = 1, unitPrice = 80 })
local either = cmd(seller, "wanted.raise", { orderId = eitherOrder.orderId, option = 1, unitPrice = 31 })
check(raise.error == "item_unavailable" and bal(buyer).available == before and bal(buyer).reserved == 170 and either.ok == true,
    "MI-25: nobody can put more money into an order only it would fill; one that takes something else too can be raised")
local dropped = cmd(buyer, "wanted.cancel", { orderId = coinOrder.orderId })
check(dropped.ok == true and bal(buyer).available == before + 70 and bal(buyer).reserved == 100,
    "MI-19: an order asking for it can be cancelled and pays everything back")

local sellerHad = bal(seller).available
ctx.clearSent()
advance(3 * 3600000)
local engine = ScriptManager.instance
local lookup = engine.FindItem
-- what a Lua error looks like, and what an exception inside the Java method does: no value, not a nil
local unanswered = { function() error("not now") end, function() end }
for _, broken in ipairs(unanswered) do
    engine.FindItem = broken
    advance(61000)
    fire("OnTickEvenPaused")
end
engine.FindItem = lookup
check(Au.operationInfo(auction.auctionId) ~= nil and bal(buyer).reserved == 100 and bal(seller).available == sellerHad,
    "MI-26: an auction whose item cannot be asked about is left alone until the next look")
advance(61000)
fire("OnTickEvenPaused")
local wonLetters = letters(buyer, "auction")
local backLetters, back = letters(seller, "return")
local told = {}
for _, s in ipairs(ctx.sent()) do
    if s.command == "market.notice" then told[s.args.kind .. ":" .. s.player:getUsername()] = s.args end
end
check(Au.operationInfo(auction.auctionId) == nil and wonLetters == 0 and bal(buyer).reserved == 0
    and bal(buyer).available == before + 170 and bal(seller).available == sellerHad and backLetters == 1,
    "MI-20: an auction of it that ends gives the bid back, pays nobody and returns the item to its seller")
check(told["auction_refund:sm-buyer"] ~= nil and told["auction_refund:sm-buyer"].price == 100
    and told["auction_unsold:sm-seller"] ~= nil and told["auction_unsold:sm-seller"].error == "item_unavailable",
    "MI-21: both sides are told")

local paused = cmd(boss, "admin.system").catalog or {}
check(paused.missing == 2 and paused.errorCode == nil and paused.items == nil,
    "MI-58: what the admin overview reads says how many rows wait, and nothing else about them (" .. tostring(paused.missing) .. ")")

-- ===== the pack is back =====
restart(true)
list = cmd(buyer, "shop.list")
local row = rowOf(list, "book")
check(row.missing == nil and row.prices.survivor.price == 130 and row.name == "Midnight blue" and row.mine == 1
    and lineOf("book") == bookLine and Shop.fileStatus().missing == nil,
    "MI-22: the row sells again by itself with the price, name and limits it had")
local one, two = buy(buyer, "book"), buy(buyer, "book")
check(one.ok == true and two.error == "player_cap", "MI-23: the purchases made before still count toward the player's limit")
local opened = cmd(buyer, "mail.claim", { mailId = parked.id })
local home = back and cmd(seller, "mail.claim", { mailId = back.id }) or {}
local deal = cmd(buyer, "market.buy", { listingId = listed.listingId, price = 90, acceptMail = true })
local filled = cmd(seller, "wanted.fill", { orderId = order.orderId, option = 1, itemIds = nails, acceptMail = true })
local named = cmd(seller, "mail.claim", { mailId = mailed.id })
check(opened.ok == true and home.ok == true and deal.ok == true and filled.ok == true and named.ok == true
    and cmd(seller, "mail.claim", { mailId = mailed.id }).ok == false and seller.inventory.count(BOOK) == 3
    and buyer.inventory.count("Base.Book") == 0 and seller.inventory.count("Base.Book") == 0,
    "MI-24: the letters open once and the listing and the order go through once the item is back")

-- ===== the liquid in a container is gone (its mod is not loaded), the container is still here =====
;(function()
    local JUICE, CAN = "GlowJuice", "Base.PetrolCan"
    local getFluid, here = Fluid.Get, true
    Fluid.Get = function(name) if name == JUICE and not here then return nil end; return getFluid(name) end
    local function filled(p)
        local can = instanceItem(CAN)
        can:getFluidContainer():addFluid(Fluid.Get(JUICE), 3.5)
        assert(p.inventory:AddItem(can) == can)
        return can
    end
    -- what a backpack holds of it: cans, and how many of them carry the whole 3.5 of the right liquid
    local function cans(p)
        local n, whole = 0, 0
        for _, it in ipairs(p.inventory.items) do
            if it:getFullType() == CAN then
                n = n + 1
                if it.fluidName == JUICE and it.fluidAmount == 3.5 then whole = whole + 1 end
            end
        end
        return n .. "/" .. whole
    end
    local letter = M.add("sm-buyer", { kind = "return", item = CAN, qty = 1, snapshot = Codec.snapshot(filled(buyer)) })
    buyer.inventory.items = {}
    local sale = cmd(seller, "market.list", { itemIds = { filled(seller):getID() }, price = 90 })
    local lot = cmd(seller, "auction.create", { itemIds = { filled(seller):getID() }, startPrice = 100, minutes = 120 })
    local first = cmd(buyer, "auction.bid", { auctionId = lot.auctionId, amount = 100 })
    assert(sale.ok and lot.ok and first.ok and cans(seller) == "0/0", tostring(sale.error) .. tostring(lot.error) .. tostring(first.error))

    here = false
    restart(true)
    local had, hers = bal(buyer), bal(seller).available
    local claim = cmd(buyer, "mail.claim", { mailId = letter.id })
    check(claim.ok == false and claim.error == "item_unavailable" and M.entryOf("sm-buyer", letter.id).state == "ready" and cans(buyer) == "0/0",
        "MI-48: a letter whose liquid is gone waits instead of handing over an empty container")
    local buyIt = cmd(buyer, "market.buy", { listingId = sale.listingId, price = 90, acceptMail = true })
    check(buyIt.error == "item_unavailable" and bal(buyer).available == had.available and Mk.operationInfo(sale.listingId) ~= nil,
        "MI-49: a listing of it is not sold, nothing charged, and it stays listed")
    local over = cmd(buyer, "auction.bid", { auctionId = lot.auctionId, amount = 200 })
    check(over.error == "item_unavailable" and bal(buyer).available == had.available and bal(buyer).reserved == had.reserved,
        "MI-50: nobody can bid on it, and nothing more is set aside")
    advance(3 * 3600000)
    fire("OnTickEvenPaused")
    local home
    for _, e in ipairs(M.list("sm-seller")) do if e.item == CAN then home = e end end
    check(Au.operationInfo(lot.auctionId) == nil and bal(buyer).reserved == had.reserved - 100 and bal(buyer).available == had.available + 100
        and bal(seller).available == hers and home ~= nil and home.kind == "return" and cans(buyer) == "0/0",
        "MI-51: its auction gives the bid back, pays nobody and returns the container to its seller")

    here = true
    restart(true)
    local opened = cmd(buyer, "mail.claim", { mailId = letter.id })
    local bought = cmd(buyer, "market.buy", { listingId = sale.listingId, price = 90, acceptMail = true })
    local kept = cmd(seller, "mail.claim", { mailId = home and home.id or "none" })
    check(opened.ok == true and bought.ok == true and kept.ok == true and cans(buyer) == "2/2" and cans(seller) == "1/1",
        "MI-52: once the liquid is back all three are handed over with the same liquid and amount")

    local juice, petrol = { name = JUICE, amount = 3.5 }, { name = "Petrol", amount = 3.5 }
    local inside = { type = "Base.Pistol", parts = { Scope = { type = CAN, fluid = juice } } }
    here = false
    local sure, why = Codec.rebuild({ type = CAN, fluid = juice })
    check(Codec.canRebuild({ type = CAN, fluid = juice }) == false and sure == nil and why == "item_unavailable"
        and Codec.canRebuild(inside) == false
        and Codec.canRebuild({ type = CAN }) == true and Codec.canRebuild({ type = CAN, fluid = petrol }) == true
        and Codec.canRebuild({ type = CAN, fluid = { name = JUICE, amount = 0 } }) == true
        and Codec.canRebuild({ type = CAN, fluid = juice, fresh = true }) == true,
        "MI-53: only a liquid that should be in there counts: an empty container, a known liquid and a new item are made as before")
    here = true
    local quiet = true
    for _, broken in ipairs({ function() error("not now") end, function() end }) do
        local get = Fluid.Get
        Fluid.Get = broken
        quiet = quiet and Codec.canRebuild({ type = CAN, fluid = juice }) == nil and Codec.canRebuild(inside) == nil
            and Codec.rebuild({ type = CAN, fluid = juice }) == nil and Codec.canRebuild({ type = CAN }) == true
        Fluid.Get = get
    end
    check(quiet, "MI-54: while liquids cannot be asked about nobody knows, which is not the same as gone")

    -- a container that takes nothing as it comes: a bottle nobody opened, an input that is locked
    knownItems["Base.Wine"] = { w = 0.3, cat = "Food", main = "Normal", fluid = true, cap = 0.75, holds = "Wine", sealed = true, tint = "white" }
    knownItems["PackMod.Keg"] = { w = 1, cat = "Food", main = "Normal", fluid = true, cap = 5, holds = "Beer", inputLocked = true }
    knownItems["PackMod.Jug"] = { w = 1, cat = "Food", main = "Normal", fluid = true, cap = 5, holds = JUICE, refuses = JUICE }
    local function bottle(name, amount)
        local b = instanceItem("Base.Wine")
        if name then b.sealed, b.fluidName, b.fluidAmount = false, name, amount end
        b = Codec.rebuild(Codec.snapshot(b))
        return b.fluidName .. " " .. b.fluidAmount .. (b.sealed and " closed" or " open") .. (b.tint and " " .. b.tint or "")
    end
    local keg = Codec.rebuild({ type = "PackMod.Keg", fluid = { name = "Beer", amount = 2 } })
    local seen = table.concat({ bottle(), bottle("Wine", 0.4), bottle("Water", 0.75), bottle("", 0) }, ", ")
    check(seen == "Wine 0.75 closed white, Wine 0.4 open, Water 0.75 open,  0 open"
        and keg.fluidName == "Beer" and keg.fluidAmount == 2 and keg.inputLocked == true,
        "MI-55: a bottle nobody opened comes back as it was; one that was opened comes back open with what was in it, or empty; a locked one keeps its liquid (" .. seen .. ")")
    knownItems["PackMod.Vat"] = { w = 1, cat = "Food", main = "Normal", fluid = true, cap = 5, unread = true }
    local full = { name = JUICE, amount = 5 }
    check(Codec.canRebuild({ type = "PackMod.Jug", fluid = juice }) == false and Codec.canRebuild({ type = "PackMod.Jug", fluid = full }) == true
        and Codec.canRebuild({ type = "PackMod.Jug", fluid = petrol }) == true
        and Codec.canRebuild({ type = "Base.Nails", fluid = petrol }) == false and Codec.canRebuild({ type = "PackMod.Vat", fluid = petrol }) == nil,
        "MI-56: a container that no longer takes its liquid, or an item that no longer holds any, is not handed over empty either")
    -- one that comes filled with two liquids, the larger of them the one wanted
    knownItems["PackMod.Mix"] = { w = 1, cat = "Food", main = "Normal", fluid = true, cap = 1, holds = "Water", blended = true }
    local pure = Codec.rebuild({ type = "PackMod.Mix", fluid = { name = "Water", amount = 1 } })
    check(pure.fluidName == "Water" and pure.fluidAmount == 1 and pure.blended == false,
        "MI-59: a new container that comes with a mixture is not taken for one holding the single liquid")
    -- a jug that comes full of juice and takes no more of it: a full one can be made again, a part of one cannot
    SV.MarketListingFeePercent = 10
    local jug = instanceItem("PackMod.Jug")
    local whole = Codec.stateCheck(jug)
    jug.fluidAmount = 2
    assert(seller.inventory:AddItem(jug) == jug)
    local purse, held = bal(seller).available, #seller.inventory.items
    local refused = cmd(seller, "market.list", { itemIds = { jug:getID() }, price = 90 })
    local stayed = bal(seller).available == purse and #seller.inventory.items == held
    jug.fluidName = "Petrol"
    local other = Codec.stateCheck(jug)
    jug.fluidAmount = 3
    local get, new = Fluid.Get, instanceItem
    Fluid.Get = function() error("not now") end
    local _, unsure = Codec.stateCheck(jug)
    Fluid.Get, instanceItem = get, function() end
    local _, unmade = Codec.stateCheck(jug)
    instanceItem = new
    check(whole == true and refused.error == "item_unavailable" and stayed and other == true
        and unsure == "item_unavailable" and unmade == "item_unavailable" and Codec.stateCheck(jug) == true,
        "MI-60: a liquid that could not be handed back is not taken in, and no fee either; one that failed once is tried again")
    SV.MarketListingFeePercent = 0
    seller.inventory:Remove(jug)
    -- a flask with an alarm clock on it: refused for its liquid, the clock must not be running
    knownItems["PackMod.Bell"] = { w = 1, cat = "Food", main = "Normal", fluid = true, cap = 5, refuses = JUICE, alarm = true }
    local makeOne, tried = instanceItem, {}
    instanceItem = function(ft) local it = makeOne(ft); it.alarmSet = false; tried[#tried + 1] = it; return it end
    local bell, rang = { type = "PackMod.Bell", fluid = juice, alarm = { hour = 6, minute = 0, set = true } }, false
    local no = Codec.rebuild(bell)
    here = false
    local gone = Codec.canRebuild(bell)
    here = true
    instanceItem = makeOne
    for _, it in ipairs(tried) do rang = rang or it.alarmSet end
    check(no == nil and gone == false and #tried == 2 and rang == false, "MI-61: an item refused for its liquid leaves no alarm on")
    for _, name in ipairs({ "Base.Wine", "PackMod.Keg", "PackMod.Jug", "PackMod.Vat", "PackMod.Mix", "PackMod.Bell" }) do knownItems[name] = nil end
    Fluid.Get = getFluid
end)()

-- ===== the ledger refuses the sale of an auction that has a bid =====
;(function()
    local lot = cmd(seller, "auction.create", { itemIds = give(seller, "Base.Hammer"), startPrice = 100, minutes = 120 })
    local bidden = cmd(buyer, "auction.bid", { auctionId = lot.auctionId, amount = 100 })
    assert(lot.ok and bidden.ok, tostring(lot.error) .. tostring(bidden.error))
    local had, hers, post, from = bal(buyer), bal(seller).available, L.post, #ctx.sent()
    L.post = function(spec)
        if spec.kind == "auction_sale" then return { ok = false, error = "insufficient_funds" } end
        return post(spec)
    end
    advance(3 * 3600000)
    fire("OnTickEvenPaused")
    L.post = post
    local told = {}
    for i = from + 1, #ctx.sent() do
        local s = ctx.sent()[i]
        if s.command == "market.notice" then told[s.args.kind .. ":" .. s.player:getUsername()] = s.args end
    end
    local hers2, his = told["auction_unsold:sm-seller"] or {}, told["auction_refund:sm-buyer"] or {}
    check(Au.operationInfo(lot.auctionId) == nil and bal(buyer).available == had.available + 100 and bal(buyer).reserved == had.reserved - 100
        and bal(seller).available == hers and hers2.error == "insufficient_funds" and his.error == "insufficient_funds" and his.price == 100,
        "MI-57: an auction whose sale the ledger refuses gives the bid back, and both notices say it was refused")
end)()

-- ===== what counts as "can still be made" beyond the item's own script =====
local make = instanceItem
instanceItem = function(ft)
    local sprite = ft == "Base.Mov_Chair" and "tiles_9" or string.match(ft, "^Moveables%.(.+)$")
    if not sprite and ft ~= "Base.Saw" then return make(ft) end
    local it = make("Base.Nails")
    if not sprite then it.getWorldSprite = function() return "" end; return it end      -- a walkie-talkie has the getter and no tile
    it.getWorldSprite = function() return string.sub(sprite, 1, 6) == "tiles_" and sprite or nil end
    return it
end
check(Codec.canRebuild({ type = "Base.tiles_1", sprite = "tiles_1" }) == true
    and Codec.canRebuild({ type = "Base.gone_1", sprite = "gone_1" }) == false,
    "MI-27: furniture whose tiles are gone cannot be made, though the engine still answers with an item")
local anyFluid = Fluid.Get
Fluid.Get = function(name) if name == "GoneMod.Juice" then return nil end; return anyFluid(name) end
check(Codec.canRebuild({ type = "Base.tiles_1", sprite = "tiles_1", fluid = { name = "Water", amount = 5 } }) == true
    and Codec.canRebuild({ type = "Base.Mov_Chair", fluid = { name = "GoneMod.Juice", amount = 5 } }) == true      -- one with a script of its own
    and Codec.canRebuild({ type = "Base.Saw", fluid = { name = "Water", amount = 5 } }) == false,
    "MI-62: a water dispenser somebody picked up full is still handed over, whatever was in it; what never stood in the world is not")
Fluid.Get = anyFluid
-- the piece an old save still holds: it loads with its sprite's name though the tiles are gone
local function piece(sprite)
    local it = make("Base.Mov_Chair")
    it.fullType = "Base." .. sprite
    it.getFullType = function() return it.fullType end
    it.getWorldSprite = function() return sprite end      -- its script is the shared Moveable one, not one of its own
    assert(seller.inventory:AddItem(it) == it)
    return it:getID()
end
ctx.files()[Codec.FILE] = { lines = { '{"categories":["Furniture","Material"],"types":[],"excludeTypes":[]}' }, opens = 0 }
assert(Codec.load())
SV.MarketListingFeePercent = 10
local tileGone, tileHere, tileLong = piece("gone_1"), piece("tiles_1"), piece("tiles_" .. string.rep("1", 123))
local chair = make("Base.Mov_Chair")
chair.getWorldSprite = function() return "gone_1" end      -- a script of its own: made from that
local purse, held = bal(seller), #seller.inventory.items
local carried, whyNot = EC.v1.snapshotItem(M.findTopLevel(seller.inventory, tileGone))      -- another mod packing it away
local sale = cmd(seller, "market.list", { itemIds = { tileGone }, price = 90 })
local lot = cmd(seller, "auction.create", { itemIds = { tileGone }, startPrice = 100, minutes = 120 })
local swap = cmd(seller, "wanted.create", { item = "Base.Nails", qty = 1,
    options = { { kind = "item", itemIds = { tileGone }, perUnit = 1 } } })
local tooLong = cmd(seller, "market.list", { itemIds = { tileLong }, price = 90 })
local kept = bal(seller).available == purse.available and bal(seller).reserved == purse.reserved and #seller.inventory.items == held
check(sale.error == "invalid_item" and lot.error == "invalid_item" and swap.error == "invalid_item" and tooLong.error == "invalid_item" and kept
    and Codec.check(chair) == true and carried == nil and whyNot == "invalid_item"
    and Codec.snapshot(M.findTopLevel(seller.inventory, tileLong)).sprite == nil      -- a picker still lists it
    and cmd(seller, "market.list", { itemIds = { tileHere }, price = 90 }).ok == true,
    "MI-46: furniture whose tiles are gone is not taken in, and no fee either: it could not be handed back")
SV.MarketListingFeePercent = 0
-- a pistol with a scope: the vanilla one goes on, the gone mod's scope of the same short name does not
local tried
instanceItem = function(ft)
    local it = make(ft)
    if ft == "Base.Pistol" then it.getWeaponPart = function(_, slot) return slot == "Scope" and it.parts[1] or nil end end
    tried = it
    return it
end
check(Codec.canRebuild({ type = "Base.Pistol", parts = { Scope = { type = "Base.x2Scope" } } }) == true
    and Codec.canRebuild({ type = "Base.Pistol", parts = { Scope = { type = "GoneMod.x2Scope" } } }) == false
    and Codec.canRebuild({ type = "Base.Pistol", parts = { Clip = { type = "Base.x2Scope" } } }) == false
    and Codec.canRebuild({ type = "GoneMod.NoSuch" }) == false      -- not in Base either: one nil, a sure answer
    and Codec.canRebuild({ type = "Base.Nails", unique = { mod = "GoneMod" } }) == false
    and Codec.canRebuild({ type = "Base.Nails" }) == true and Codec.canRebuild(nil) == false,
    "MI-28: a missing part or the missing mod of a unique item counts too")
local alarmed = Codec.canRebuild({ type = "Base.WristWatch_Right_DigitalBlack", alarm = { hour = 6, minute = 0, set = true } })
check(alarmed == true and tried.alarmHour == 6 and tried:isAlarmSet() == false,
    "MI-38: a clock made only to see whether it can be made is not left with its alarm on")
instanceItem = make
knownItems["PackMod.Blade"] = { w = 1, cat = "ToolWeapon", main = "Weapon", weapon = true }      -- shown nowhere before
local blade = { type = "PackMod.Blade", condition = 3, parts = { Scope = { type = "Base.x2Scope" } } }
local quiet = true
for _, broken in ipairs(unanswered) do
    engine.FindItem = broken
    local shown, none, why = Codec.preview(blade), Codec.rebuild(blade)
    local gave, said = EC.v1.rebuildItem(blade)
    quiet = quiet and shown.cond == 3 and shown.condMax == nil and none == nil and why == "item_unavailable"
        and Codec.canRebuild(blade) == nil and gave == nil and said == "item_unavailable"
end
engine.FindItem = function(self, ft) if ft == "Base.x2Scope" then error("not now") end; return lookup(self, ft) end
local part = Codec.canRebuild(blade)
engine.FindItem = lookup
check(quiet and part == nil and Codec.preview(blade).condMax ~= nil,
    "MI-45: while items cannot be asked about, lists still show them, nothing is handed over, and the next look asks again")
knownItems["PackMod.Blade"] = nil
check(EC.hidesItemName("Base.PetrolCan") == true and EC.hidesItemName("GoneMod.PetrolCan") == false,
    "MI-39: whether an item shows a name of its own is not read off a Base item of the same short name")

-- ===== an item comes or goes without a change to the file =====
local function reloadPushes()
    ctx.clearSent()
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    local n = 0
    for _, s in ipairs(ctx.sent()) do if s.command == "shop.list" and s.player == buyer then n = n + 1 end end
    return n
end
local same = reloadPushes()
pack(false)
local gone, still = reloadPushes(), reloadPushes()
pack(true)
check(same == 0 and gone == 1 and still == 0 and reloadPushes() == 1,
    "MI-40: reloading the same file tells everyone online when an item it names came or went, and nobody otherwise")

-- ===== the query other mods read (MinidoracatEconomy.v1.Client), through the real client =====
;(function()
    local old = { require = require, client = EC.Client, events = Events, isClient = isClient, send = sendClientCommand,
        getPlayer = getPlayer, getText = getText, getTextOrNull = getTextOrNull, v1client = EC.v1 and EC.v1.Client }
    local added, sent, readId = {}, 0, nil
    Events = setmetatable({}, { __index = function(_, name)
        return { Add = function(fn) added[name] = fn end, Remove = function() end }
    end })
    require = function(name)
        if name == "MinidoracatEconomy/ECReadGate" then dofile(ctx.media .. "/client/MinidoracatEconomy/ECReadGate.lua")
        elseif name == "MinidoracatEconomy/ECEntitlementClient" then EC.Client.Entitlements = { RENTAL_PERIODS_MAX = 12 } end
        return true
    end
    isClient = function() return true end
    getPlayer = function() return {} end
    getText = function(key) return (string.gsub(key, "^IGUI_MinidoracatEconomy_", "")) end
    getTextOrNull = function() return nil end
    sendClientCommand = function(_, _, command, args)
        sent = sent + 1
        if command == "shop.list" then readId = args.requestId end
    end
    EC.Client = nil
    dofile(ctx.media .. "/client/MinidoracatEconomy/ECClient.lua")
    local Q = EC.v1.Client
    local function server(command, args) added.OnServerCommand(EC.COMMAND_MODULE, command, args) end
    -- one answer as "field=value" in a fixed order, so an extra or a missing field shows
    local function said(fullType)
        local out, names = {}, {}
        local answer = Q.getShopItem(fullType)
        for k in pairs(answer) do names[#names + 1] = k end
        EC.sortSafe(names, function(a, b) return a < b end)
        for i, k in ipairs(names) do out[i] = k .. "=" .. tostring(answer[k]) end
        return table.concat(out, " ")
    end
    local calls = 0
    local _, badCall = Q.onShopChanged("no")
    -- what the first one raises cannot even become text; the second counts only calls without arguments
    assert(Q.onShopChanged(function() error(setmetatable({}, { __tostring = function() error("again") end })) end)
        and Q.onShopChanged(function(...) if select("#", ...) == 0 then calls = calls + 1 end end))
    local function moved(fn) local n = calls; fn(); return calls > n end
    local noArg, why = Q.getShopItem("")
    check(Q.API_REVISION >= 8 and Q.CAPABILITIES.shopState == true and noArg == nil and why == "invalid_args"
        and badCall == "invalid_args" and Q.getShopItem(7) == nil and said("Base.Axe") == "item=Base.Axe state=unknown",
        "MI-29: before the shop's list arrives the answer is unknown; a bad argument is refused")

    added.OnGameStart()
    added.OnTick()
    local coins = { { id = "survivor", enabled = true, marketUnit = true, nameOverride = "Shells" }, { id = "cat", enabled = true, marketUnit = true } }
    local hello = moved(function() server("hello.ack", { login = "a", account = "a", unclaimed = 0, currencies = coins }) end)
    local function sale(id, item, over)
        local it = { id = id, item = item, qty = 2, dailyCapScope = "player", mine = 0, enabled = true,
            prices = { survivor = { price = 120, enabled = true, buyback = false }, cat = { price = 3, enabled = true, buyback = false } } }
        for k, v in pairs(over or {}) do it[k] = v end
        return it
    end
    local function shelf(seq, items, revision)
        server("shop.list", { ok = true, account = "a", revision = revision or "r", shopSeq = seq, through = seq, items = items,
            buyback = { byCurrency = {} }, requestId = readId })
    end
    local empty = moved(function() shelf(1, {}, "0") end) and said("Base.Axe")
    local listEvent = moved(function() shelf(2, {
        sale("free", "Base.Free"),
        sale("some", "Base.Some", { remaining = 4, dailyCapScope = "global", perPlayerCap = 3, mine = 1 }),
        sale("out", "Base.Out", { remaining = 0, dailyCapScope = "global", perPlayerCap = 3 }),
        sale("full", "Base.Full", { remaining = 4, dailyCapScope = "global", perPlayerCap = 3, mine = 3 }),
        sale("today", "Base.Today", { remaining = 0, dailyCap = 5 }),
        sale("off", "Base.Off", { enabled = false }),
        sale("sellonly", "Base.SellOnly", { prices = { survivor = { price = 9, enabled = false, buyback = true } } }),
        sale("gone", "Pack.Gone", { missing = true }),
        sale("cats", "Base.Cats", { prices = { cat = { price = 3, enabled = true } } }),
        sale("two-gone", "Base.Two", { enabled = false }), sale("two-out", "Base.Two", { remaining = 0, dailyCapScope = "global" }),
        sale("two-sale", "Base.Two", { qty = 1 }), sale("two-late", "Base.Two", { qty = 9 }),
        sale("full-name", "Base.Plank", { enabled = false }), sale("short-name", "Plank"), sale("gone-nails", "Pack.Nails", { missing = true }),
    }) end)
    local quoted = " price=120 qty=2"
    sent = 0
    check(hello and empty == "item=Base.Axe state=unknown" and said("Base.Axe") == "item=Base.Axe state=unlisted" and listEvent,
        "MI-30: a list the server could not read is unknown, a list without the item is unlisted")
    check(said("Base.Free") == "currency=survivor currencyName=Shells id=free item=Base.Free" .. quoted .. " state=on_sale"
        and said("Base.Some") == "currency=survivor currencyName=Shells id=some item=Base.Some" .. quoted .. " remaining=2 state=on_sale",
        "MI-31: an item on sale brings its price, currency and shares: none without a limit, else the smaller of the shelf and this player's room")
    check(said("Base.Out") == "currency=survivor currencyName=Shells id=out item=Base.Out" .. quoted .. " remaining=0 state=sold_out"
        and said("Base.Full") == "currency=survivor currencyName=Shells id=full item=Base.Full" .. quoted .. " remaining=0 state=limit_reached"
        and said("Base.Today") == "currency=survivor currencyName=Shells id=today item=Base.Today" .. quoted .. " remaining=0 state=limit_reached",
        "MI-32: sold out for everyone and bought up by this player are two answers")
    check(said("Base.Off") == "id=off item=Base.Off state=stopped" and said("Base.SellOnly") == "id=sellonly item=Base.SellOnly state=stopped"
        and said("Pack.Gone") == "id=gone item=Pack.Gone state=missing",
        "MI-33: off the shelf, only bought back, and an item the server does not have carry no price")
    check(said("Base.Two") == "currency=survivor currencyName=Shells id=two-sale item=Base.Two price=120 qty=1 state=on_sale",
        "MI-34: of several rows of one item the first one that can be bought answers")
    local manager = ScriptManager.instance
    local find = manager.FindItem
    manager.FindItem = function() error("not now") end
    EC.Client.shop.items = copy(EC.Client.shop.items)      -- a list nobody asked about yet
    local unsure = Q.getShopItem("Base.Plank").state
    manager.FindItem = find
    check(unsure == "unknown" and Q.getShopItem("Base.Plank").id == "short-name" and Q.getShopItem("Pack.Nails").state == "missing"
        and Q.getShopItem("Base.Nails").state == "unlisted",
        "MI-41: a row written without its module answers for the item it sells; a missing one never for the Base item")
    local config = moved(function() server("config", { currencies = { { id = "survivor", enabled = false, marketUnit = true }, coins[2] } }) end)
    local cats, some = Q.getShopItem("Base.Cats"), Q.getShopItem("Base.Free")
    check(config and cats.currency == "cat" and cats.price == 3 and some.currency == "cat" and some.price == 3 and sent == 0,
        "MI-35: a currency switched off leaves the next one; asking never sends anything")
    server("config", { currencies = coins, options = {}, optionsRev = 5 })
    local late = moved(function() EC.Client.adoptCurrencies({ currencies = {}, optionsRev = 4 }) end)
    local kept = Q.getShopItem("Base.Free").currency
    local reply = moved(function() EC.Client.adoptCurrencies({ currencies = { coins[2] }, optionsRev = 7 }) end)
    local behind = moved(function() server("config", { currencies = coins, options = { fromPush = true }, optionsRev = 6 }) end)
    check(not late and kept == "survivor" and reply and not behind and Q.getShopItem("Base.Free").currency == "cat"
        and EC.Client.options.fromPush == true and moved(function() server("config", { currencies = coins, options = {}, optionsRev = 7 }) end)
        and Q.getShopItem("Base.Free").currency == "survivor",
        "MI-42: an admin reply that brings the currencies is told as well; a snapshot older than the one shown changes nothing")
    server("hello.ack", { login = "a", account = "a", unclaimed = 0, currencies = { coins[2] }, optionsRev = 6 })
    local lateHello = Q.getShopItem("Base.Free").currency
    server("config", { currencies = coins })
    local stock = moved(function() server("shop.stock", { id = "some", remaining = 0, revision = "r", shopSeq = 3, through = 2 }) end)
    local after = Q.getShopItem("Base.Some")
    local soldOut = after.state == "sold_out" and after.remaining == 0
    after.state = "touched"
    soldOut = soldOut and Q.getShopItem("Base.Some").state == "sold_out"
    local slots = moved(function() server("shop.slots", { revision = "r", shopSeq = 4, through = 3, nowMinute = 1,
        items = { { id = "some", remaining = 9, rs = -1 } } }) end)
    check(stock and soldOut and slots and Q.getShopItem("Base.Some").state == "on_sale" and Q.getShopItem("Base.Some").remaining == 2,
        "MI-36: someone else's purchase and a restock are told and answered from the same snapshot; the answer is a copy")
    local locked = moved(function() server("identity.unverified", { seq = 5 }) end)
    check(locked and said("Base.Free") == "item=Base.Free state=unknown", "MI-37: without an account the answer is unknown again")

    advance(60000)
    added.OnGameStart()
    server("hello.ack", { login = "a", account = "a", unclaimed = 0, currencies = { coins[2] }, optionsRev = 0 })
    shelf(9, { sale("free", "Base.Free") })
    check(lateHello == "survivor" and Q.getShopItem("Base.Free").currency == "cat",
        "MI-47: a handshake older than the currencies shown changes nothing, and another server starts its own count")
    local before = said("Base.Free")
    isClient = function() return false end
    added.OnGameStart()
    check(string.find(before, "state=on_sale", 1, true) ~= nil and said("Base.Free") == "item=Base.Free state=unknown",
        "MI-43: a single-player game after a server does not answer with that server's shop")
    local names = getItemName
    getItemName = function(ft) return (string.gsub(ft, "^.+%.", "")) end
    check(EC.Client.itemLabel("Base.Nails") == "Nails" and EC.Client.itemLabel("GoneMod.Nails") == "GoneMod.Nails",
        "MI-44: an item that is not here is shown by its type, not by the name of a Base item")
    getItemName = names

    require, EC.Client, Events, isClient = old.require, old.client, old.events, old.isClient
    sendClientCommand, getPlayer, getText, getTextOrNull = old.send, old.getPlayer, old.getText, old.getTextOrNull
    if EC.v1 then EC.v1.Client = old.v1client end
end)()

pack(false)
knownItems["Base.Book"] = savedBook
SV.ShopBuybackEnabled, SV.ShopBuybackPerAccountDaily, SV.ShopBuybackServerDaily = saved.bb, saved.acct, saved.srv
SV.MarketListingFeePercent, SV.MarketSalesTaxPercent = saved.fee, saved.tax
ctx.setOnline({})
