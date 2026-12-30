--[[
Configurable shop buyback schedules (ECBuybackSchedule / ECShop / ECAdmin) - behaviour scenarios,
run by scripts/smoke_harness.lua. The harness passes its fake PZ globals, clock and `check`;
money, ModData, mailbox, recovery journal, catalog files, events and commands all go through the
real modules. The sale side (daily random restock, per-player limit, notices) runs on the same helpers.
Every check counts toward the harness EXPECTED_ASSERTIONS (BS-1..53, RK-1..26).
]]

local ctx = ...
local check, fire, fakePlayer = ctx.check, ctx.fire, ctx.fakePlayer
local EC = MinidoracatEconomy
local S, L, X = EC.Server, EC.Ledger, EC.Export
local Shop, R, M = S.Shop, EC.Rewards, S.Mailbox
local SV = SandboxVars.MinidoracatEconomy

local B = assert(EC.BuybackSchedule)

local savedHour, savedZone = SV.RewardDayResetHour, SV.RewardTimezoneUTC
local savedBbOn = SV.ShopBuybackEnabled
local savedBbAcct, savedBbSrv = SV.ShopBuybackPerAccountDaily, SV.ShopBuybackServerDaily
local savedBalMax = SV.BalanceMax
local savedEgg = knownItems["Base.Egg"]

local serial = 0
local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, value in pairs(v) do out[k] = copy(value) end
    return out
end

local function advance(ms)
    ctx.setNow(ctx.now() + ms)
end

local function cmd(p, name, args)
    serial = serial + 1
    advance(700)
    args = args or {}
    args.requestId = args.requestId or ("bs-" .. serial)
    withCurrency(name, args)
    local sent = ctx.sent()
    local first = #sent + 1
    fire("OnClientCommand", EC.COMMAND_MODULE, name, p, args)
    local replyName = name == "hello" and "hello.ack" or name
    for _ = 1, 500 do
        for i = first, #sent do
            if sent[i].player == p and sent[i].command == replyName then return sent[i].args end
        end
        if name ~= "admin.auditFile" and name ~= "admin.auditDetail" then break end
        fire("OnTickEvenPaused")
    end
    error("missing reply: " .. name)
end

local function fileText()
    local f = ctx.files()[Shop.FILE]
    return f and table.concat(f.lines, "\n") or ""
end

local function writeCatalogFile(rows)
    local lines = { "{", '  "items": [' }
    for i, row in ipairs(rows) do
        lines[#lines + 1] = "    " .. EC.jsonEncode(row) .. (i < #rows and "," or "")
    end
    lines[#lines + 1] = "  ]"
    lines[#lines + 1] = "}"
    ctx.files()[Shop.FILE] = { lines = lines, opens = 0 }
end

local function findRow(snap, id)
    if type(snap) ~= "table" or type(snap.items) ~= "table" then return nil end
    for _, it in ipairs(snap.items) do
        if it.id == id then return it end
    end
    return nil
end

local function sellOnce(p, skuId, itemType, unitQty, count, currency)
    local ids = {}
    for i = 1, unitQty * count do
        local it = instanceItem(itemType)
        assert(p.inventory:AddItem(it) == it)
        ids[i] = it:getID()
    end
    return cmd(p, "shop.sell", { id = skuId, itemIds = ids, currency = currency or "survivor", revision = Shop.revision() })
end

local function sellShares(p, skuId, itemType, unitQty, totalShares)
    local left, lastRes = totalShares, nil
    local maxBatch = math.min(Shop.countMax(), math.floor(Shop.ITEMS_PER_BUY_MAX / unitQty))
    while left > 0 do
        local n = math.min(left, maxBatch)
        lastRes = sellOnce(p, skuId, itemType, unitQty, n)
        if not lastRes.ok then return false, lastRes end
        left = left - n
    end
    return true, lastRes
end

local function build1440()
    local parts = {}
    for m = 0, 1439 do parts[m + 1] = m .. ":1" end
    return table.concat(parts, ",")
end

local function fresh(tag)
    ctx.store()[EC.MODDATA_KEY] = nil
    ctx.clearFiles()
    ctx.clearSent()
    SV.RewardDayResetHour, SV.RewardTimezoneUTC = 0, 8
    SV.ShopBuybackEnabled = true
    SV.ShopBuybackPerAccountDaily = 100000
    SV.ShopBuybackServerDaily = 1000000
    SV.BalanceMax = nil
    knownItems["Base.Egg"] = { w = 0.1, cat = "Food", main = "Food" }
    worldSprites = { ["100,200,0"] = "MinidoracatEconomy_terminal_0" }
    local dayStart = R.nextResetMs(ctx.now() + 86400000)
    ctx.setNow(dayStart)
    fire("OnServerStarted")
    local boss = fakePlayer(tag .. "-admin"); boss.role = "admin"
    local mod = fakePlayer(tag .. "-mod"); mod.role = "moderator"
    local buyer = fakePlayer(tag .. "-buyer"); buyer.x, buyer.y = 101, 200; buyer.inventory = fakeInventory(500)
    ctx.setOnline({ boss, mod, buyer })
    assert(cmd(boss, "terminal.register", { x = 100, y = 200, z = 0, kind = "atm" }).ok)
    return boss, mod, buyer, dayStart
end

local function quote(price, bid, bb)
    return { survivor = { price = price or 10, bidPrice = bid or 5, buyback = bb ~= false } }
end

local function countPushes(p, fromIdx)
    local sent = ctx.sent()
    local n, last = 0, nil
    for i = fromIdx, #sent do
        local s = sent[i]
        if s.player == p and (s.command == "shop.list" or s.command == "shop.slots") then
            n = n + 1
            last = s.args
        end
    end
    return n, last
end

local all1440 = build1440()

io.write("scenario BS: configurable buyback schedules\n")

-- ===== 1. shared ECBuybackSchedule unit checks (BS-1..6) =====
;(function()
    local okTime = B.time(0) == "00:00" and B.time(5) == "00:05" and B.time(59) == "00:59"
        and B.time(60) == "01:00" and B.time(720) == "12:00" and B.time(750) == "12:30"
        and B.time(1439) == "23:59" and B.time(1440) == "00:00"
        and B.time(1500) == "01:00" and B.time(2879) == "23:59"
    check(okTime, "BS-1: ECBuybackSchedule loads with ECShop and B.time formats 24h HH:MM modulo 1440")

    local okPT = B.parseTime("00:00") == 0 and B.parseTime("00:01") == 1
        and B.parseTime("09:30") == 570 and B.parseTime("0930") == 570
        and B.parseTime("12:00") == 720 and B.parseTime("23:59") == 1439 and B.parseTime("2359") == 1439
        and B.parseTime("24:00") == nil and B.parseTime("23:60") == nil and B.parseTime("12:5") == nil
        and B.parseTime("-01:00") == nil and B.parseTime("abc") == nil
        and B.parseTime("") == nil and B.parseTime(nil) == nil and B.parseTime(720) == nil
    check(okPT, "BS-2: B.parseTime accepts HH:MM and HHMM in 0..1439 and refuses invalid clocks")

    local okShare = B.share(40, 2, 1) == 20 and B.share(40, 2, 2) == 20
        and B.share(10, 3, 1) == 4 and B.share(10, 3, 2) == 3 and B.share(10, 3, 3) == 3
        and B.share(30, 8, 1) == 4 and B.share(30, 8, 6) == 4 and B.share(30, 8, 7) == 3 and B.share(30, 8, 8) == 3
        and B.share(60, 12, 1) == 5 and B.share(60, 12, 12) == 5
        and B.share(1440, 1440, 1) == 1 and B.share(1440, 1440, 1440) == 1
    check(okShare, "BS-3: B.share splits 1-based lots evenly with remainder given to the earliest lots")

    local okParse = false
    if B then
        local p2 = B.parse("0:20,720:20", 40)
        local p1 = B.parse("360:15", 15)
        local p3 = B.parse("60:5,750:15,1140:20", 40)
        local pMax = B.parse(all1440, 1440)
        okParse = p2 ~= nil and #p2.minutes == 2 and p2.minutes[1] == 0 and p2.minutes[2] == 720
            and p2.totals[1] == 20 and p2.totals[2] == 40
            and p1 ~= nil and #p1.minutes == 1 and p1.minutes[1] == 360 and p1.totals[1] == 15
            and p3 ~= nil and #p3.minutes == 3 and p3.minutes[1] == 60 and p3.minutes[2] == 750 and p3.minutes[3] == 1140
            and p3.totals[1] == 5 and p3.totals[2] == 20 and p3.totals[3] == 40
            and pMax ~= nil and #pMax.minutes == 1440 and pMax.minutes[1] == 0 and pMax.minutes[1440] == 1439
            and pMax.totals[1] == 1 and pMax.totals[1440] == 1440
    end
    check(okParse, "BS-4: B.parse returns strictly increasing minutes and cumulative totals for 1, 2, 3 and 1440 lots")

    local okBad = B ~= nil
    if okBad then
        local badCases = {
            { "", 40 }, { nil, 40 }, { 123, 40 }, { {}, 40 },
            { "0:1", 0 }, { "0:1", -5 },
            { "0:10,720:20", 40 }, { "0:25,720:20", 40 },
            { "0:0,720:40", 40 }, { "0:-5,720:45", 40 },
            { "0:20,0:20", 40 }, { "720:20,720:20", 40 },
            { "720:20,0:20", 40 }, { "0:10,720:10,360:20", 40 },
            { "-1:20,720:20", 40 }, { "0:20,1440:20", 40 },
            { "bad", 40 }, { "0:20,", 40 }, { ",0:20", 40 },
            { "0:20.5,720:19.5", 40 }, { "0:20:1", 40 }, { "0:", 40 }, { ":40", 40 },
        }
        for _, c in ipairs(badCases) do
            if B.parse(c[1], c[2]) ~= nil then okBad = false; break end
        end
    end
    check(okBad, "BS-5: B.parse refuses empty, non-string, cap<=0, sum mismatch, non-positive qty, duplicates, disorder, out-of-range and malformed strings")

    check(B.next(nil) == nil and B.next("") == nil,
        "BS-6: B.next returns nil for absent or empty schedule summary")
end)()

-- ===== 2. unscheduled egg 40, non-egg, custom 1/8/12/1440, delayed first lot, non-midnight & hints (BS-7..14) =====
;(function()
    local boss, _, buyer, dayStart = fresh("bs-core")
    local addPlain = cmd(boss, "admin.catalog", { action = "add", id = "plain_egg", item = "Base.Egg", qty = 1,
        enabled = false, buybackCap = 40, prices = quote(10, 5, true), revision = Shop.revision() })
    local addUncap = cmd(boss, "admin.catalog", { action = "add", id = "plank_free", item = "Base.Plank", qty = 1,
        enabled = false, buybackCap = 0, prices = quote(10, 5, true), revision = Shop.revision() })
    local addApple = cmd(boss, "admin.catalog", { action = "add", id = "apple_sched", item = "Base.Apple", qty = 1,
        enabled = false, buybackCap = 60, buybackSchedule = "0:20,480:20,960:20",
        prices = quote(10, 5, true), revision = Shop.revision() })

    local snap0 = Shop.snapshot(buyer:getUsername(), dayStart)
    local rEgg, rFree, rApple = findRow(snap0, "plain_egg"), findRow(snap0, "plank_free"), findRow(snap0, "apple_sched")
    local sold25 = sellShares(buyer, "plain_egg", "Base.Egg", 1, 25)
    check(addPlain.ok and addUncap.ok and rEgg ~= nil and rEgg.buybackRemaining == 40
        and rEgg.bs == nil and rEgg.buybackSchedule == nil
        and sold25 and Shop.buybackSkuRoom("plain_egg", ctx.now()) == 15
        and L.getBalance(buyer:getUsername(), "survivor").available == 125
        and rFree ~= nil and rFree.bs == nil and Shop.buybackSkuRoom("plank_free", dayStart) == nil,
        "BS-7: unscheduled Base.Egg cap 40 is open all day (25 shares sell at midnight); uncapped SKU has nil room and no bs")

    local an, ac, aq, at
    if B and rApple then an, ac, aq, at = B.next(rApple.bs) end
    check(addApple.ok and rApple ~= nil and rApple.buybackSchedule == nil and rApple.buybackRemaining == 20
        and an == 3 and ac == "08:00" and aq == 20 and at == false
        and Shop.buybackSkuRoom("apple_sched", dayStart + 480 * 60000 - 1) == 20
        and Shop.buybackSkuRoom("apple_sched", dayStart + 480 * 60000) == 40
        and Shop.buybackSkuRoom("apple_sched", dayStart + 960 * 60000) == 60,
        "BS-8: non-egg SKU follows its schedule and carries only compact bs in snapshot")

    -- 1 lot with delayed start (03:00 opens 15)
    local add1 = cmd(boss, "admin.catalog", { action = "add", id = "lot1", item = "Base.Twine", qty = 1,
        enabled = false, buybackCap = 15, buybackSchedule = "180:15",
        prices = quote(10, 5, true), revision = Shop.revision() })
    local earlyRefuse = sellOnce(buyer, "lot1", "Base.Twine", 1, 1)
    local snapDelay = Shop.snapshot(buyer:getUsername(), dayStart)
    local rDelay = findRow(snapDelay, "lot1")
    local dn1, dc1, dq1, dt1
    if B and rDelay then dn1, dc1, dq1, dt1 = B.next(rDelay.bs) end
    local beforeOpen = Shop.buybackSkuRoom("lot1", dayStart + 180 * 60000 - 1)
    ctx.setNow(dayStart + 180 * 60000)
    local atOpen = Shop.buybackSkuRoom("lot1", ctx.now())
    local okAll15 = sellShares(buyer, "lot1", "Base.Twine", 1, 15)
    local over15 = sellOnce(buyer, "lot1", "Base.Twine", 1, 1)
    local cand15 = cmd(buyer, "shop.candidates", { id = "lot1", currency = "survivor" })
    local dn2, dc2, dq2, dt2
    if B and cand15.buyback then dn2, dc2, dq2, dt2 = B.next(cand15.buyback.bs) end
    check(add1.ok and earlyRefuse.ok == false and earlyRefuse.error == "buyback_cap_sku" and earlyRefuse.remaining == 0
        and dn1 == 1 and dc1 == "03:00" and dq1 == 15 and dt1 == false
        and beforeOpen == 0 and atOpen == 15 and okAll15 and over15.error == "buyback_cap_sku"
        and cand15.buyback.skuRemaining == 0 and dn2 == 1 and dc2 == "03:00" and dq2 == 15 and dt2 == true,
        "BS-9: single delayed lot stays closed until its minute, opens full cap, then points to next day's first lot when exhausted")

    -- 8 custom arbitrary-minute lots (cap 30, including 00:17, 12:05, 23:59)
    local add8 = cmd(boss, "admin.catalog", { action = "add", id = "lot8", item = "Base.Rope", qty = 1,
        enabled = false, buybackCap = 30, buybackSchedule = "0:4,17:4,180:4,480:4,725:4,900:4,1200:3,1439:3",
        prices = quote(10, 5, true), revision = Shop.revision() })
    local snap8a = Shop.snapshot(buyer:getUsername(), dayStart + 17 * 60000)
    local snap8b = Shop.snapshot(buyer:getUsername(), dayStart + 1200 * 60000)
    local r8a, r8b = findRow(snap8a, "lot8"), findRow(snap8b, "lot8")
    local n8a, c8a, q8a, t8a
    local n8b, c8b, q8b, t8b
    if B and r8a and r8b then
        n8a, c8a, q8a, t8a = B.next(r8a.bs)
        n8b, c8b, q8b, t8b = B.next(r8b.bs)
    end
    check(add8.ok
        and Shop.buybackSkuRoom("lot8", dayStart) == 4
        and Shop.buybackSkuRoom("lot8", dayStart + 17 * 60000 - 1) == 4
        and Shop.buybackSkuRoom("lot8", dayStart + 17 * 60000) == 8
        and Shop.buybackSkuRoom("lot8", dayStart + 725 * 60000 - 1) == 16
        and Shop.buybackSkuRoom("lot8", dayStart + 725 * 60000) == 20
        and Shop.buybackSkuRoom("lot8", dayStart + 1439 * 60000 - 1) == 27
        and Shop.buybackSkuRoom("lot8", dayStart + 1439 * 60000) == 30
        and Shop.buybackSkuRoom("lot8", dayStart + 1440 * 60000) == 4
        and n8a == 8 and c8a == "03:00" and q8a == 4 and t8a == false
        and n8b == 8 and c8b == "23:59" and q8b == 3 and t8b == false,
        "BS-10: 8 arbitrary-minute lots open on exact minute boundaries including 00:17, 12:05 and 23:59 and wrap at day flip")

    -- 12 even lots across the day (cap 60)
    local parts12 = {}
    for i = 0, 11 do parts12[i + 1] = (i * 120) .. ":5" end
    local add12 = cmd(boss, "admin.catalog", { action = "add", id = "lot12", item = "Base.Nails", qty = 1,
        enabled = false, buybackCap = 60, buybackSchedule = table.concat(parts12, ","),
        prices = quote(10, 1, true), revision = Shop.revision() })
    local r12 = findRow(Shop.snapshot(buyer:getUsername(), dayStart), "lot12")
    local n12, c12, q12, t12
    if B and r12 then n12, c12, q12, t12 = B.next(r12.bs) end
    check(add12.ok
        and Shop.buybackSkuRoom("lot12", dayStart) == 5
        and Shop.buybackSkuRoom("lot12", dayStart + 600 * 60000 - 1) == 25
        and Shop.buybackSkuRoom("lot12", dayStart + 600 * 60000) == 30
        and Shop.buybackSkuRoom("lot12", dayStart + 1320 * 60000) == 60
        and n12 == 12 and c12 == "02:00" and q12 == 5 and t12 == false,
        "BS-11: 12 even lots release 5 shares every 2 hours and report the next lot")

    -- 1440 lots (max: one every minute)
    local add1440 = cmd(boss, "admin.catalog", { action = "add", id = "lot1440", item = "Base.Screws", qty = 1,
        enabled = false, buybackCap = 1440, buybackSchedule = all1440,
        prices = quote(10, 1, true), revision = Shop.revision() })
    local rel1440 = cmd(boss, "admin.catalog", { action = "reload" })
    local r1440 = findRow(Shop.snapshot(buyer:getUsername(), dayStart), "lot1440")
    local n1440, c1440, q1440, t1440
    if B and r1440 then n1440, c1440, q1440, t1440 = B.next(r1440.bs) end
    local read1440 = cmd(boss, "admin.catalog", { action = "schedule", id = "lot1440", revision = Shop.revision() })
    check(add1440.ok and rel1440.ok and r1440 ~= nil and r1440.buybackSchedule == nil
        and Shop.buybackSkuRoom("lot1440", dayStart) == 1
        and Shop.buybackSkuRoom("lot1440", dayStart + 719 * 60000) == 720
        and Shop.buybackSkuRoom("lot1440", dayStart + 720 * 60000) == 721
        and Shop.buybackSkuRoom("lot1440", dayStart + 1439 * 60000) == 1440
        and n1440 == 1440 and c1440 == "00:01" and q1440 == 1 and t1440 == false
        and read1440.ok and read1440.scheduleId == "lot1440" and read1440.buybackSchedule == all1440 and read1440.buybackUsed == 0,
        "BS-12: 1440-lot schedule persists and reloads cleanly, stays compact on snapshot, and reads back in full via admin.catalog schedule")

    -- Non-midnight reset hour and fractional / negative timezone metadata
    SV.RewardDayResetHour, SV.RewardTimezoneUTC = 6, 8
    local r6 = R.nextResetMs(ctx.now() + 86400000)
    local addShift = cmd(boss, "admin.catalog", { action = "add", id = "shift_sku", item = "Base.Bandage", qty = 1,
        enabled = false, buybackCap = 50, buybackSchedule = "0:10,750:15,1140:25",
        prices = quote(10, 5, true), revision = Shop.revision() })
    local sh0 = Shop.snapshot(buyer:getUsername(), r6)
    local beforeSecond = Shop.buybackSkuRoom("shift_sku", r6 + 750 * 60000 - 1)
    local sh1 = Shop.snapshot(buyer:getUsername(), r6 + 750 * 60000)
    local beforeThird = Shop.buybackSkuRoom("shift_sku", r6 + 1140 * 60000 - 1)
    local sh0Row, sh1Row = findRow(sh0, "shift_sku"), findRow(sh1, "shift_sku")
    local sn0, sc0, sq0, st0
    local sn1, sc1, sq1, st1
    if B and sh0Row and sh1Row then
        sn0, sc0, sq0, st0 = B.next(sh0Row.bs)
        sn1, sc1, sq1, st1 = B.next(sh1Row.bs)
    end
    ctx.setNow(r6 + 1140 * 60000)
    local sh2 = Shop.snapshot(buyer:getUsername(), ctx.now())
    local sold50 = sellShares(buyer, "shift_sku", "Base.Bandage", 1, 50)
    local cand50 = cmd(buyer, "shop.candidates", { id = "shift_sku", currency = "survivor" })
    local sn2, sc2, sq2, st2
    if B and cand50.buyback then sn2, sc2, sq2, st2 = B.next(cand50.buyback.bs) end
    SV.RewardDayResetHour, SV.RewardTimezoneUTC = 4, 5.5
    local rHalf = R.nextResetMs(ctx.now() + 86400000)
    local shHalf = Shop.snapshot(buyer:getUsername(), rHalf + 720 * 60000)
    SV.RewardDayResetHour, SV.RewardTimezoneUTC = 23, -5
    local sh23 = Shop.snapshot(buyer:getUsername(), rHalf)
    SV.RewardDayResetHour, SV.RewardTimezoneUTC = 0, 8
    check(addShift.ok
        and sh0.resetMinute == 360 and sh0.zoneMinutes == 480 and sh0.nowMinute == 360
        and sh0Row ~= nil and sh0Row.buybackRemaining == 10 and sn0 == 3 and sc0 == "18:30" and sq0 == 15 and st0 == false
        and beforeSecond == 10
        and sh1.nowMinute == 1110 and sh1Row ~= nil and sh1Row.buybackRemaining == 25 and sn1 == 3 and sc1 == "01:00" and sq1 == 25 and st1 == false
        and beforeThird == 25
        and sh2.nowMinute == 60 and sold50 and cand50.buyback.skuRemaining == 0 and sn2 == 3 and sc2 == "06:00" and sq2 == 10 and st2 == true
        and shHalf.resetMinute == 240 and shHalf.zoneMinutes == 330 and shHalf.nowMinute == 960
        and sh23.resetMinute == 1380 and sh23.zoneMinutes == -300,
        "BS-13: non-midnight reset and timezone shift snapshot clock fields and next-lot HH:MM with nextRewardDay flag")

    -- shop.list, shop.candidates, shop.sell and Shop.buybackView carry matching numeric bs; buybackSkuRoom stays one number
    local nextMid = R.nextResetMs(ctx.now() + 86400000)
    ctx.setNow(nextMid)
    local roomVal, roomExtra = Shop.buybackSkuRoom("apple_sched", nextMid)
    local viewApple = Shop.buybackView(buyer:getUsername(), nextMid, "apple_sched")
    local listRes = cmd(buyer, "shop.list")
    local listApple, listPlain = findRow(listRes, "apple_sched"), findRow(listRes, "plain_egg")
    local candApple = cmd(buyer, "shop.candidates", { id = "apple_sched", currency = "survivor" })
    local sellApple = sellOnce(buyer, "apple_sched", "Base.Apple", 1, 1)
    local candPlain = cmd(buyer, "shop.candidates", { id = "plain_egg", currency = "survivor" })
    local sellPlain = sellOnce(buyer, "plain_egg", "Base.Egg", 1, 1)
    local ln, lc, lq, lt
    local vn, vc, vq, vt
    local cn, cc, cq, ct
    local pn, pc, pq, pt
    if B and listApple and viewApple and candApple.buyback and sellApple.buyback then
        ln, lc, lq, lt = B.next(listApple.bs)
        vn, vc, vq, vt = B.next(viewApple.bs)
        cn, cc, cq, ct = B.next(candApple.buyback.bs)
        pn, pc, pq, pt = B.next(sellApple.buyback.bs)
    end
    check(roomVal == 20 and roomExtra == nil
        and listApple ~= nil and listApple.buybackSchedule == nil and type(listApple.bs) == "number"
        and type(viewApple.bs) == "number" and type(candApple.buyback.bs) == "number" and type(sellApple.buyback.bs) == "number"
        and ln == 3 and lc == "08:00" and lq == 20 and lt == false
        and vn == 3 and vc == "08:00" and vq == 20 and vt == false
        and cn == 3 and cc == "08:00" and cq == 20 and ct == false
        and sellApple.ok and pn == 3 and pc == "08:00" and pq == 20 and pt == false
        and listPlain ~= nil and listPlain.bs == nil
        and candPlain.buyback.bs == nil and sellPlain.ok and sellPlain.buyback.bs == nil,
        "BS-14: buybackSkuRoom stays a single number while snapshot and buybackView agree on numeric bs and omit it when unscheduled")
end)()

-- ===== 3. batch buybackTimes, refusals, cap mismatch, clear, preserve & persistence (BS-15..22) =====
;(function()
    local boss, _, buyer, dayStart = fresh("bs-admin")
    writeCatalogFile({
        { id = "p60", item = "Base.Apple", qty = 1, category = "food", enabled = false, buybackCap = 60, prices = quote(10, 5, true) },
        { id = "p40", item = "Base.Egg", qty = 1, category = "food", enabled = false, buybackCap = 40, prices = quote(10, 5, true) },
        { id = "p30", item = "Base.Plank", qty = 1, category = "material", enabled = false, buybackCap = 30, prices = quote(10, 5, true) },
        { id = "p0", item = "Base.Bandage", qty = 1, category = "medical", enabled = false, buybackCap = 0, prices = quote(10, 5, true) },
        { id = "p2", item = "Base.Twine", qty = 1, category = "material", enabled = false, buybackCap = 2, prices = quote(10, 5, true) },
    })
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    local function schedOf(id)
        return cmd(boss, "admin.catalog", { action = "schedule", id = id, revision = Shop.revision() })
    end

    -- BS-15: batch distribute 3 lots and 8 lots (remainder to earliest lots), independence after batch
    local b3 = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p40", "p30" },
        fields = { buybackTimes = "0,480,1080" }, revision = Shop.revision() })
    local s60a, s40a, s30a = schedOf("p60"), schedOf("p40"), schedOf("p30")
    local b8 = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p30" },
        fields = { buybackTimes = "0,180,360,540,720,900,1080,1260" }, revision = Shop.revision() })
    local s60b, s30b = schedOf("p60"), schedOf("p30")
    local solo = cmd(boss, "admin.catalog", { action = "set", id = "p60",
        buybackSchedule = "0:30,720:30", revision = Shop.revision() })
    local s30After = schedOf("p30")
    check(b3.ok
        and s60a.buybackSchedule == "0:20,480:20,1080:20"
        and s40a.buybackSchedule == "0:14,480:13,1080:13"
        and s30a.buybackSchedule == "0:10,480:10,1080:10"
        and b8.ok
        and s60b.buybackSchedule == "0:8,180:8,360:8,540:8,720:7,900:7,1080:7,1260:7"
        and s30b.buybackSchedule == "0:4,180:4,360:4,540:4,720:4,900:4,1080:3,1260:3"
        and solo.ok and s30After.buybackSchedule == "0:4,180:4,360:4,540:4,720:4,900:4,1080:3,1260:3",
        "BS-15: batch buybackTimes distributes each SKU's cap with remainder to earlier lots and keeps SKUs independent")

    -- BS-16: batch refusals change nothing (cap=0, cap<n, simultaneous buybackCap, stale or missing revision)
    local before16, rev16 = fileText(), Shop.revision()
    local refZero = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p0" },
        fields = { buybackTimes = "0,720" }, revision = rev16 })
    local refShort = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p2" },
        fields = { buybackTimes = "0,480,960" }, revision = rev16 })
    local refBoth = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p40" },
        fields = { buybackTimes = "0,720", buybackCap = 50 }, revision = rev16 })
    local refStale = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p40" },
        fields = { buybackTimes = "0,720" }, revision = "0:stale" })
    local refNoRev = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p40" },
        fields = { buybackTimes = "0,720" } })
    local refNoRevClr = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60" },
        fields = { buybackTimes = "" } })
    check(refZero.ok == false and refZero.error == "invalid_args" and refZero.extra ~= nil
        and refZero.extra.field == "buybackTimes" and refZero.extra.id == "p0"
        and refShort.ok == false and refShort.error == "invalid_args" and refShort.extra ~= nil
        and refShort.extra.field == "buybackTimes" and refShort.extra.id == "p2"
        and refBoth.ok == false and refBoth.error == "invalid_args" and refBoth.extra ~= nil
        and refBoth.extra.field == "buybackTimes"
        and refStale.ok == false and refStale.error == "catalog_stale"
        and refNoRev.ok == false and refNoRev.error == "catalog_stale"
        and refNoRevClr.ok == false and refNoRevClr.error == "catalog_stale"
        and fileText() == before16 and Shop.revision() == rev16,
        "BS-16: batch refuses cap=0, cap<lot count, non-clear buybackTimes+buybackCap and stale or missing revision with zero changes")

    -- BS-17: batch clear buybackTimes="" and clear + new buybackCap together
    local clrBatch = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p40" },
        fields = { buybackTimes = "" }, revision = Shop.revision() })
    local clrAndCap = cmd(boss, "admin.catalog", { action = "batch", ids = { "p30" },
        fields = { buybackTimes = "", buybackCap = 50 }, revision = Shop.revision() })
    local snapClr = Shop.snapshot(buyer:getUsername(), dayStart)
    check(clrBatch.ok and schedOf("p60").buybackSchedule == "" and schedOf("p40").buybackSchedule == ""
        and findRow(snapClr, "p60").bs == nil and Shop.buybackSkuRoom("p60", dayStart) == 60
        and clrAndCap.ok and schedOf("p30").buybackSchedule == "" and Shop.sku("p30").buybackCap == 50,
        "BS-17: batch buybackTimes='' clears schedules and allows changing buybackCap in the same batch")

    -- BS-18: batch malformed buybackTimes and disallowed buybackSchedule refused with zero changes
    local before18, rev18 = fileText(), Shop.revision()
    local badTimes = { "0,0", "720,0", "0,1440", "-1,720", "bad", "0,", ",0", 123 }
    local allRefused18 = true
    for _, bt in ipairs(badTimes) do
        local r = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60" },
            fields = { buybackTimes = bt }, revision = rev18 })
        if r.ok ~= false or r.error ~= "invalid_args" or not r.extra or r.extra.field ~= "buybackTimes" then
            allRefused18 = false
            break
        end
    end
    local batchSched = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60" },
        fields = { buybackSchedule = "0:30,720:30" }, revision = rev18 })
    check(allRefused18
        and batchSched.ok == false and (batchSched.error == "unknown_field" or batchSched.error == "invalid_args")
        and fileText() == before18 and Shop.revision() == rev18,
        "BS-18: batch refuses malformed buybackTimes and rejects buybackSchedule with zero changes")

    -- Seed p40 with an active schedule for single-SKU checks
    assert(cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackSchedule = "0:20,720:20", revision = Shop.revision() }).ok)

    -- BS-19: single set / add / file reload invalid buybackSchedule refusals, stale revision, zero changes
    local before19, rev19 = fileText(), Shop.revision()
    local badSet = {
        { id = "p0", s = "0:10,720:10" },
        { id = "p40", s = "0:10,720:20" },
        { id = "p40", s = "0:25,720:20" },
        { id = "p40", s = "0:20,0:20" },
        { id = "p40", s = "720:20,0:20" },
        { id = "p40", s = "0:20,1440:20" },
        { id = "p40", s = "-1:20,720:20" },
        { id = "p40", s = "0:0,720:40" },
        { id = "p40", s = "0:-5,720:45" },
        { id = "p40", s = "bad" },
        { id = "p40", s = "0:20," },
        { id = "p40", s = 123 },
    }
    local okBadSet = true
    for _, tc in ipairs(badSet) do
        local r = cmd(boss, "admin.catalog", { action = "set", id = tc.id,
            buybackSchedule = tc.s, revision = rev19 })
        if r.ok ~= false or r.error ~= "invalid_args" or not r.extra or r.extra.field ~= "buybackSchedule" then
            okBadSet = false
            break
        end
    end
    local badAddZero = cmd(boss, "admin.catalog", { action = "add", id = "bad_zero", item = "Base.Nails", qty = 1,
        buybackCap = 0, buybackSchedule = "0:10", prices = quote(10, 5, true), revision = rev19 })
    local badAddSum = cmd(boss, "admin.catalog", { action = "add", id = "bad_sum", item = "Base.Nails", qty = 1,
        buybackCap = 40, buybackSchedule = "0:10,720:10", prices = quote(10, 5, true), revision = rev19 })
    local badSetTimes = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackTimes = "0,720", revision = rev19 })
    local badAddTimes = cmd(boss, "admin.catalog", { action = "add", id = "bad_times", item = "Base.Nails", qty = 1,
        buybackCap = 40, buybackTimes = "0,720", prices = quote(10, 5, true), revision = rev19 })
    local staleSet = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackSchedule = "0:10,720:30", revision = "0:stale" })
    local noRevSet = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackSchedule = "0:10,720:30" })
    local noRevClr = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackSchedule = "" })
    local noRevAdd = cmd(boss, "admin.catalog", { action = "add", id = "norev_add", item = "Base.Nails", qty = 1,
        buybackCap = 40, buybackSchedule = "0:20,720:20", prices = quote(10, 5, true) })
    local unchangedBeforeReload = fileText() == before19 and Shop.revision() == rev19
    writeCatalogFile({
        { id = "p40", item = "Base.Egg", qty = 1, category = "food", enabled = false, buybackCap = 40,
            buybackSchedule = "720:20,0:20", prices = quote(10, 5, true) },
    })
    local badReload = cmd(boss, "admin.catalog", { action = "reload" })
    local fs19 = Shop.fileStatus()
    -- restore disk file to match loaded catalog
    ctx.files()[Shop.FILE] = { lines = {}, opens = 0 }
    for line in string.gmatch(before19 .. "\n", "(.-)\n") do
        ctx.files()[Shop.FILE].lines[#ctx.files()[Shop.FILE].lines + 1] = line
    end
    check(okBadSet
        and badAddZero.ok == false and badAddZero.error == "invalid_args" and badAddZero.extra ~= nil and badAddZero.extra.field == "buybackSchedule"
        and badAddSum.ok == false and badAddSum.error == "invalid_args" and badAddSum.extra ~= nil and badAddSum.extra.field == "buybackSchedule"
        and badSetTimes.ok == false and (badSetTimes.error == "unknown_field" or badSetTimes.error == "invalid_args")
        and badAddTimes.ok == false and (badAddTimes.error == "unknown_field" or badAddTimes.error == "invalid_args")
        and staleSet.ok == false and staleSet.error == "catalog_stale"
        and noRevSet.ok == false and noRevSet.error == "catalog_stale"
        and noRevClr.ok == false and noRevClr.error == "catalog_stale"
        and noRevAdd.ok == false and noRevAdd.error == "catalog_stale"
        and unchangedBeforeReload
        and badReload.ok == false and badReload.error == "catalog_invalid"
        and fs19.errorDetail ~= nil and fs19.errorDetail.field == "buybackSchedule"
        and Shop.revision() == rev19 and schedOf("p40").buybackSchedule == "0:20,720:20",
        "BS-19: set, add and file reload refuse invalid buybackSchedule, buybackTimes on single SKU and stale or missing revision with zero changes")

    -- BS-20: changing buybackCap without updating or clearing mismatched schedule is refused
    local before20, rev20 = fileText(), Shop.revision()
    local capUp = cmd(boss, "admin.catalog", { action = "set", id = "p40", buybackCap = 50, revision = rev20 })
    local capZero = cmd(boss, "admin.catalog", { action = "set", id = "p40", buybackCap = 0, revision = rev20 })
    local capBatch = cmd(boss, "admin.catalog", { action = "batch", ids = { "p60", "p40" },
        fields = { buybackCap = 50 }, revision = rev20 })
    local stayed20 = fileText() == before20 and Shop.revision() == rev20
    local capWithSched = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackCap = 60, buybackSchedule = "0:30,720:30", revision = rev20 })
    local newCap, newSchedule = Shop.sku("p40").buybackCap, schedOf("p40").buybackSchedule
    local capWithClear = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackCap = 0, buybackSchedule = "", revision = Shop.revision() })
    check(capUp.ok == false and capUp.error == "invalid_args" and capUp.extra ~= nil
        and capUp.extra.field == "buybackSchedule" and capUp.extra.id == "p40"
        and capZero.ok == false and capZero.error == "invalid_args" and capZero.extra ~= nil
        and capZero.extra.field == "buybackSchedule" and capZero.extra.id == "p40"
        and capBatch.ok == false and capBatch.error == "invalid_args" and capBatch.extra ~= nil
        and capBatch.extra.field == "buybackSchedule" and capBatch.extra.id == "p40"
        and stayed20
        and capWithSched.ok and newCap == 60 and newSchedule == "0:30,720:30"
        and capWithClear.ok and Shop.sku("p40").buybackCap == 0 and schedOf("p40").buybackSchedule == "",
        "BS-20: changing buybackCap without matching/clearing schedule is refused with zero changes; matching update or clear succeeds")

    -- BS-21: editing unrelated fields preserves schedule; single clear removes it and repeat clear is a no-op
    assert(cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackCap = 40, buybackSchedule = "0:20,720:20", revision = Shop.revision() }).ok)
    local editOther = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        qty = 2, category = "other", name = "Farm egg", dailyCap = 3, enabled = true,
        prices = { survivor = { bidPrice = 6 } }, revision = Shop.revision() })
    local batchOther = cmd(boss, "admin.catalog", { action = "batch", ids = { "p40" },
        fields = { category = "food" }, revision = Shop.revision() })
    local kept = schedOf("p40").buybackSchedule
    local cleared = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackSchedule = "", revision = Shop.revision() })
    local clearedAgain = cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackSchedule = "", revision = Shop.revision() })
    check(editOther.ok and batchOther.ok and kept == "0:20,720:20"
        and cleared.ok and schedOf("p40").buybackSchedule == ""
        and string.find(fileText(), '"buybackSchedule"', 1, true) == nil
        and Shop.buybackSkuRoom("p40", dayStart) == 40
        and clearedAgain.ok and clearedAgain.extra ~= nil and clearedAgain.extra.changes == 0,
        "BS-21: unrelated set/batch edits keep buybackSchedule intact; empty string clears it and repeat clear is no-op")

    -- BS-22: write to disk, reload and restart read back identically
    assert(cmd(boss, "admin.catalog", { action = "set", id = "p40",
        buybackSchedule = "0:15,360:10,900:15", revision = Shop.revision() }).ok)
    local diskHas = string.find(fileText(), '"buybackSchedule":"0:15,360:10,900:15"', 1, true) ~= nil
    local rel22 = cmd(boss, "admin.catalog", { action = "reload" })
    local afterRel = schedOf("p40").buybackSchedule
    fire("OnServerStarted")
    local afterRestart = schedOf("p40").buybackSchedule
    check(diskHas and rel22.ok and afterRel == "0:15,360:10,900:15" and afterRestart == "0:15,360:10,900:15"
        and Shop.buybackSkuRoom("p40", dayStart) == 15
        and Shop.buybackSkuRoom("p40", dayStart + 360 * 60000) == 25
        and Shop.buybackSkuRoom("p40", dayStart + 900 * 60000) == 40,
        "BS-22: buybackSchedule writes to catalog.json and survives reload and restart identically")
end)()

-- ===== 4. admin.catalog schedule gate, response fields and error cases (BS-23..24) =====
;(function()
    local boss, mod, buyer, dayStart = fresh("bs-gate")
    writeCatalogFile({
        { id = "sched", item = "Base.Apple", qty = 1, category = "food", enabled = false,
            buybackCap = 40, buybackSchedule = "0:20,720:20", prices = quote(10, 5, true) },
        { id = "plain", item = "Base.Twine", qty = 1, category = "material", enabled = false,
            buybackCap = 0, prices = quote(10, 5, true) },
    })
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    assert(sellShares(buyer, "sched", "Base.Apple", 1, 6))
    assert(sellShares(buyer, "plain", "Base.Twine", 1, 2))
    local rev = Shop.revision()

    local admSched = cmd(boss, "admin.catalog", { action = "schedule", id = "sched", revision = rev })
    local modSched = cmd(mod, "admin.catalog", { action = "schedule", id = "sched", revision = rev })
    local admPlain = cmd(boss, "admin.catalog", { action = "schedule", id = "plain", revision = rev })
    check(admSched.ok and admSched.scheduleId == "sched" and admSched.buybackSchedule == "0:20,720:20"
        and admSched.buybackUsed == 6 and admSched.items == nil and admSched.nowMinute == 0 and admSched.revision == rev
        and admSched.perms ~= nil and admSched.perms.read == true and admSched.perms.write == true
        and modSched.ok and modSched.scheduleId == "sched" and modSched.buybackSchedule == "0:20,720:20"
        and modSched.buybackUsed == 6 and modSched.perms ~= nil and modSched.perms.read == true and modSched.perms.write == false
        and admPlain.ok and admPlain.scheduleId == "plain" and admPlain.buybackSchedule == "" and admPlain.buybackUsed == 2,
        "BS-23: admin and read-only role read full schedule, used count without the catalog; unscheduled returns empty string")

    local before24 = fileText()
    local userSched = cmd(buyer, "admin.catalog", { action = "schedule", id = "sched", revision = rev })
    local modSet = cmd(mod, "admin.catalog", { action = "set", id = "sched", buybackSchedule = "", revision = rev })
    local modBatch = cmd(mod, "admin.catalog", { action = "batch", ids = { "sched" },
        fields = { buybackTimes = "" }, revision = rev })
    local staleSched = cmd(boss, "admin.catalog", { action = "schedule", id = "sched", revision = "0:stale" })
    local ghostSched = cmd(boss, "admin.catalog", { action = "schedule", id = "missing", revision = rev })
    local badIdSched = cmd(boss, "admin.catalog", { action = "schedule", id = 99, revision = rev })
    check(userSched.ok == false and userSched.error == "forbidden"
        and userSched.scheduleId == nil and userSched.buybackSchedule == nil
        and userSched.buybackUsed == nil and userSched.items == nil
        and modSet.ok == false and modSet.error == "forbidden"
        and modBatch.ok == false and modBatch.error == "forbidden"
        and staleSched.ok == false and staleSched.error == "catalog_stale" and staleSched.scheduleId == nil
        and ghostSched.ok == false and ghostSched.error == "unknown_sku" and ghostSched.scheduleId == nil
        and badIdSched.ok == false and (badIdSched.error == "invalid_args" or badIdSched.error == "unknown_sku")
        and badIdSched.scheduleId == nil
        and fileText() == before24,
        "BS-24: non-admin schedule read leaks nothing, read-only write is forbidden, stale/unknown/invalid schedule reads fail cleanly")
    assert(dayStart > 0)
end)()

-- ===== 5. over-used after schedule tightening & rollback repayment (BS-25..26) =====
;(function()
    local boss, _, buyer, dayStart = fresh("bs-ledger")
    writeCatalogFile({
        { id = "tight", item = "Base.Apple", qty = 1, category = "food", enabled = false,
            buybackCap = 30, prices = quote(10, 5, true) },
        { id = "apple_rb", item = "Base.Bandage", qty = 1, category = "medical", enabled = false,
            buybackCap = 30, buybackSchedule = "60:10,300:10,600:10", prices = quote(10, 5, true) },
    })
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)

    -- Sell 18 shares before 08:00, then tighten schedule to 0:12,600:5,900:13 (totals 12, 17, 30)
    assert(sellShares(buyer, "tight", "Base.Apple", 1, 18))
    ctx.setNow(dayStart + 480 * 60000) -- 08:00
    assert(cmd(boss, "admin.catalog", { action = "set", id = "tight",
        buybackSchedule = "0:12,600:5,900:13", revision = Shop.revision() }).ok)
    local room8 = Shop.buybackSkuRoom("tight", ctx.now())
    local used8 = cmd(boss, "admin.catalog", { action = "schedule", id = "tight", revision = Shop.revision() }).buybackUsed
    local deny8 = sellOnce(buyer, "tight", "Base.Apple", 1, 1)
    ctx.setNow(dayStart + 600 * 60000) -- 10:00 (cumulative 17 <= 18)
    local room10 = Shop.buybackSkuRoom("tight", ctx.now())
    local deny10 = sellOnce(buyer, "tight", "Base.Apple", 1, 1)
    ctx.setNow(dayStart + 900 * 60000) -- 15:00 (cumulative 30 -> 12 left)
    local room15 = Shop.buybackSkuRoom("tight", ctx.now())
    local sold12 = sellShares(buyer, "tight", "Base.Apple", 1, 12)
    local deny13 = sellOnce(buyer, "tight", "Base.Apple", 1, 1)
    -- Lower cap below today's used (used=30, new cap=20 with schedule 0:10,720:10) -> 0 all day
    local lowered = cmd(boss, "admin.catalog", { action = "set", id = "tight",
        buybackCap = 20, buybackSchedule = "0:10,720:10", revision = Shop.revision() })
    check(room8 == 0 and used8 == 18 and deny8.error == "buyback_cap_sku" and deny8.remaining == 0
        and room10 == 0 and deny10.error == "buyback_cap_sku" and deny10.remaining == 0
        and room15 == 12 and sold12 and deny13.error == "buyback_cap_sku" and deny13.remaining == 0
        and lowered.ok and Shop.buybackSkuRoom("tight", dayStart + 900 * 60000) == 0
        and Shop.buybackSkuRoom("tight", dayStart + 1439 * 60000) == 0,
        "BS-25: tightening schedule or cap below today's used count never re-grants shares; only cumulative excess above used opens")

    -- BS-26: rollback repayment for non-egg delayed schedule (same-day across lots + across midnight before first lot)
    local d1 = R.nextResetMs(ctx.now() + 86400000)
    local rb1 = fakePlayer("bs-rb1"); rb1.x, rb1.y = 101, 200; rb1.inventory = fakeInventory(500)
    local rb2 = fakePlayer("bs-rb2"); rb2.x, rb2.y = 101, 200; rb2.inventory = fakeInventory(500)
    ctx.setOnline({ boss, rb1, rb2 })
    ctx.setNow(d1 + 90 * 60000) -- 01:30 (first lot 01:00 opened 10)
    proofSettle()
    local cp1 = copy(ctx.store()[EC.MODDATA_KEY])
    local s1 = sellOnce(rb1, "apple_rb", "Base.Bandage", 1, 2)
    proofSettle()
    ctx.store()[EC.MODDATA_KEY] = cp1
    ctx.setNow(d1 + 300 * 60000) -- 05:00 (second lot opened, cumulative 20)
    fire("OnServerStarted")
    cmd(rb1, "hello")
    proofPump("bs-rb1")
    local roomAfterRb1 = Shop.buybackSkuRoom("apple_rb", ctx.now())
    local balRb1 = L.getBalance("bs-rb1", "survivor").available

    -- Second rollback across midnight into next day 00:30 (before delayed 01:00 first lot)
    ctx.setNow(d1 + 600 * 60000) -- 10:00 (cumulative 30)
    proofSettle()
    local cp2 = copy(ctx.store()[EC.MODDATA_KEY])
    local s2 = sellOnce(rb2, "apple_rb", "Base.Bandage", 1, 1)
    proofSettle()
    ctx.store()[EC.MODDATA_KEY] = cp2
    local d2 = d1 + 86400000
    ctx.setNow(d2 + 30 * 60000) -- next day 00:30, before 01:00 first lot
    fire("OnServerStarted")
    cmd(rb2, "hello")
    proofPump("bs-rb2")
    local roomBeforeFirst = Shop.buybackSkuRoom("apple_rb", d2 + 60 * 60000 - 1)
    local roomAtFirst = Shop.buybackSkuRoom("apple_rb", d2 + 60 * 60000)
    local usedD2 = cmd(boss, "admin.catalog", { action = "schedule", id = "apple_rb", revision = Shop.revision() }).buybackUsed
    check(s1.ok and balRb1 == 10 and roomAfterRb1 == 18 and L.conservation("survivor") == 0
        and s2.ok and L.getBalance("bs-rb2", "survivor").available == 5
        and roomBeforeFirst == 0 and roomAtFirst == 9 and usedD2 == 1,
        "BS-26: rollback repayment on a generic delayed schedule debits the repayment day bucket even before the first lot opens")
end)()

-- ===== 6. multi-SKU tick pushes without duplicates & 1000-SKU simultaneous release / wire limit (BS-27..29) =====
;(function()
    local boss, _, buyer, dayStart = fresh("bs-push")
    writeCatalogFile({
        { id = "s1", item = "Base.Apple", qty = 1, category = "food", enabled = false,
            buybackCap = 20, buybackSchedule = "0:10,180:10", prices = quote(10, 5, true) },
        { id = "s2", item = "Base.Egg", qty = 1, category = "food", enabled = false,
            buybackCap = 30, buybackSchedule = "0:10,180:10,360:10", prices = quote(10, 5, true) },
        { id = "s3", item = "Base.Plank", qty = 1, category = "material", enabled = false,
            buybackCap = 10, buybackSchedule = "360:10", prices = quote(10, 5, true) },
    })
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    ctx.clearSent()

    -- 02:59:59.999 -> no push
    ctx.setNow(dayStart + 180 * 60000 - 1)
    fire("OnTickEvenPaused")
    local pre180 = countPushes(buyer, 1)

    -- 03:00:00.000 -> s1 and s2 open together: exactly one shop.slots push, plus views.changed for admin only
    local from180 = #ctx.sent() + 1
    ctx.setNow(dayStart + 180 * 60000)
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    fire("OnTickEvenPaused")
    local at180, snap180 = countPushes(buyer, from180)
    local after180From = #ctx.sent() + 1
    fire("OnTickEvenPaused")
    ctx.setNow(dayStart + 180 * 60000 + 1000)
    fire("OnTickEvenPaused")
    local dup180 = countPushes(buyer, after180From)
    local notified = {}
    local sent = ctx.sent()
    for i = from180, #sent do
        local s = sent[i]
        if s.command == "views.changed" and type(s.args.scopes) == "table" then
            for _, sc in ipairs(s.args.scopes) do
                if sc == "shop" then notified[s.player] = true end
            end
        end
    end

    -- 05:59:59.999 -> no push; 06:00:00.000 -> s2 and s3 open together: exactly one push, no repeat
    local pre360From = #ctx.sent() + 1
    ctx.setNow(dayStart + 360 * 60000 - 1)
    fire("OnTickEvenPaused")
    local pre360 = countPushes(buyer, pre360From)
    local from360 = #ctx.sent() + 1
    ctx.setNow(dayStart + 360 * 60000)
    fire("OnTickEvenPaused")
    local at360, snap360 = countPushes(buyer, from360)
    local after360From = #ctx.sent() + 1
    ctx.setNow(dayStart + 360 * 60000 + 1000)
    fire("OnTickEvenPaused")
    local dup360 = countPushes(buyer, after360From)
    local _, other = countPushes(boss, from360)
    local beforePrivate = cmd(buyer, "hello").shopThrough
    local read = cmd(buyer, "shop.list")
    local offer = cmd(buyer, "shop.candidates", { id = "s2", currency = "survivor" })
    check(snap180.shopSeq and snap360.through == snap180.shopSeq and snap360.shopSeq > snap180.shopSeq
        and other.shopSeq == snap360.shopSeq and other.through == snap360.through
        and read.through == snap360.shopSeq and read.shopSeq > read.through and offer.ok and offer.shopSeq > read.shopSeq,
        "SO-11: releases link across unchanged reloads, share one number with all recipients and precede list and backpack reads")
    local afterPrivate = cmd(buyer, "hello").shopThrough
    local beforePush = #ctx.sent() + 1
    Shop.pushAll()
    local _, first = countPushes(boss, beforePush)
    local _, second = countPushes(buyer, beforePush)
    check(beforePrivate == snap360.shopSeq and afterPrivate == beforePrivate
        and cmd(buyer, "hello").shopThrough == second.through and second.through > beforePrivate,
        "SO-18: a login sees the last broadcast, including full resets, but not intervening private reads")
    local prev = #ctx.sent() + 1
    ctx.setNow(dayStart + 350 * 60000)
    fire("OnTickEvenPaused")
    local _, rollback = countPushes(buyer, prev)
    check(first.through and first.through == second.through and first.through > offer.shopSeq and rollback
        and rollback.through == second.through and rollback.shopSeq > second.shopSeq
        and findRow(rollback, "s2").buybackRemaining == 20,
        "SO-12: a same-revision full push anchors every recipient before a newer clock rollback delta")
    ctx.setNow(dayStart + 360 * 60000 + 1500)
    fire("OnTickEvenPaused")

    -- Clear all schedules -> next day's old boundaries push nothing
    assert(cmd(boss, "admin.catalog", { action = "batch", ids = { "s1", "s2", "s3" },
        fields = { buybackTimes = "" }, revision = Shop.revision() }).ok)
    SV.ShopBuybackPerAccountDaily = 5
    assert(sellShares(buyer, "s1", "Base.Apple", 1, 1))
    local empty = cmd(buyer, "shop.list").buyback.byCurrency.survivor
    local afterClearFrom = #ctx.sent() + 1
    ctx.setNow(dayStart + 86400000)
    fire("OnTickEvenPaused")
    local nReset, reopened = countPushes(buyer, afterClearFrom)
    check(empty.accountRemaining == 0 and nReset == 1 and reopened.buyback.byCurrency.survivor.accountRemaining == 5
        and findRow(reopened, "s1").buybackRemaining == 20, "BS-30: all-day catalogs restore personal coins and shares on reset")
    afterClearFrom = #ctx.sent() + 1
    ctx.setNow(dayStart + 86400000 + 180 * 60000)
    fire("OnTickEvenPaused")
    local afterClearPushes = countPushes(buyer, afterClearFrom)

    check(pre180 == 0 and at180 == 1 and dup180 == 0
        and snap180 ~= nil and findRow(snap180, "s1").buybackRemaining == 20
        and findRow(snap180, "s2").buybackRemaining == 20 and findRow(snap180, "s3") == nil and snap180.buyback == nil
        and notified[boss] == true and not notified[buyer]
        and pre360 == 0 and at360 == 1 and dup360 == 0
        and snap360 ~= nil and findRow(snap360, "s2").buybackRemaining == 30
        and findRow(snap360, "s3").buybackRemaining == 10
        and afterClearPushes == 0,
        "BS-27: shared release times coalesce into one shop.slots push plus admin views.changed, never repeat, and stop once cleared")

    SV.RewardDayResetHour, SV.RewardTimezoneUTC = 6, 5.5
    local start = #ctx.sent() + 1
    advance(1000)
    fire("OnTickEvenPaused")
    local nChanged, changed = countPushes(buyer, start)
    check(nChanged == 1 and changed.zoneMinutes == 330 and changed.resetMinute == 360,
        "BS-31: changed clock settings refresh all-day catalogs before the first schedule is created")
    SV.RewardDayResetHour, SV.RewardTimezoneUTC = 0, 8

    -- BS-28: 1000 scheduled SKUs opening at the same boundary
    local bulkDay = R.nextResetMs(ctx.now() + 86400000)
    ctx.setNow(bulkDay)
    local bulk = {}
    for i = 1, Shop.MAX_SKUS do
        bulk[i] = { id = "k" .. i, item = "Base.Twine", qty = 1, category = "material", enabled = false,
            buybackCap = 40, buybackSchedule = "0:20,720:20", prices = quote(10, 5, true) }
    end
    writeCatalogFile(bulk)
    local rel1000 = cmd(boss, "admin.catalog", { action = "reload" })
    local snap1000 = Shop.snapshot(buyer:getUsername(), bulkDay)
    local snap1000Bytes = S.wireBytes(snap1000)
    local all20 = #snap1000.items == Shop.MAX_SKUS
    for _, it in ipairs(snap1000.items) do
        if it.buybackRemaining ~= 20 or type(it.bs) ~= "number" or it.buybackSchedule ~= nil then
            all20 = false
            break
        end
    end
    local kn, kc, kq, kt
    if B and snap1000.items[1] then kn, kc, kq, kt = B.next(snap1000.items[1].bs) end
    ctx.clearSent()
    ctx.setNow(bulkDay + 720 * 60000 - 1)
    fire("OnTickEvenPaused")
    local pre1000 = countPushes(buyer, 1)
    local from1000 = #ctx.sent() + 1
    ctx.setNow(bulkDay + 720 * 60000)
    fire("OnTickEvenPaused")
    local at1000, push1000 = countPushes(buyer, from1000)
    local dup1000From = #ctx.sent() + 1
    ctx.setNow(bulkDay + 720 * 60000 + 1000)
    fire("OnTickEvenPaused")
    local dup1000 = countPushes(buyer, dup1000From)
    local all40 = push1000 ~= nil and #push1000.items == Shop.MAX_SKUS and push1000.buyback == nil
        and S.wireBytes(push1000) < snap1000Bytes / 2
    if all40 then
        for _, it in ipairs(push1000.items) do
            if it.buybackRemaining ~= 40 then all40 = false; break end
        end
    end
    check(rel1000.ok and Shop.fileStatus().count == Shop.MAX_SKUS
        and snap1000Bytes <= S.REPLY_MAX_BYTES and all20
        and kn == 2 and kc == "12:00" and kq == 20 and kt == false
        and pre1000 == 0 and at1000 == 1 and dup1000 == 0 and all40,
        "BS-28: 1000 scheduled SKUs opening together stay under S.REPLY_MAX_BYTES and emit one compact shop.slots push without duplicates")

    -- BS-29: REPLY_MAX_BYTES guards oversized 1000-row request and push; worst-case scheduled row x 1000 fits budget
    local limitWas = S.REPLY_MAX_BYTES
    S.REPLY_MAX_BYTES = 5000
    local tooBigReq = cmd(buyer, "shop.list")
    local dropFrom = #ctx.sent() + 1
    ctx.setNow(bulkDay + 86400000)
    fire("OnTickEvenPaused")
    local droppedPush = countPushes(buyer, dropFrom)
    S.REPLY_MAX_BYTES = limitWas

    local maxLots = { "0:1", "1:998561" }
    for m = 2, 1439 do maxLots[m + 1] = m .. ":1" end
    writeCatalogFile({
        { id = "w", item = "Base.Twine", qty = 50, dailyCap = 1000000, dailyCapScope = "lifetime",
            buybackCap = 1000000, buybackSchedule = table.concat(maxLots, ","), category = "x",
            prices = { survivor = { price = 1000000000, bidPrice = 999999999, buyback = true },
                cat = { price = 1000000000, bidPrice = 999999999, buyback = true } } },
    })
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    local worstSnap = cmd(buyer, "shop.list")
    local worstRow = findRow(worstSnap, "w")
    local hasCompactBs = worstRow ~= nil and type(worstRow.bs) == "number" and worstRow.buybackSchedule == nil
    local bsWire = hasCompactBs and (S.wireBytes("bs") + S.wireBytes(worstRow.bs)) or 0
    local wn, wc, wq, wt
    if B and hasCompactBs then wn, wc, wq, wt = B.next(worstRow.bs) end
    if worstRow then
        worstRow.id = string.rep("i", Shop.ID_MAX)
        worstRow.item = string.rep("t", 128)
        worstRow.category = string.rep("\228\184\173", Shop.CATEGORY_MAX)
        worstRow.name = string.rep("\228\184\173", Shop.NAME_MAX)
    end
    local per = worstRow and S.wireBytes(worstRow) or 0
    for i = 1, Shop.MAX_SKUS do worstSnap.items[i] = worstRow end
    local whole = S.wireBytes(worstSnap)
    check(tooBigReq.ok == false and tooBigReq.error == "reply_too_large" and droppedPush == 0
        and hasCompactBs and bsWire == 14
        and wn == 1440 and wc == "00:01" and wq == 998561 and wt == false
        and whole <= S.REPLY_MAX_BYTES,
        "BS-29: S.REPLY_MAX_BYTES guards oversized 1000-row replies and pushes; packed numeric bs (14B) keeps 1000 max-length rows under limit (" .. per .. " bytes/row, " .. whole .. " in all)")
end)()

-- The file list stays compact; opening its key restores the complete catalog change.
;(function()
    local boss = fresh("bs-audit")
    local id = "auditlots"
    assert(cmd(boss, "admin.catalog", { action = "add", id = id, item = "Base.Screws", qty = 1,
        enabled = false, buybackCap = 1440, buybackSchedule = all1440,
        prices = quote(10, 1, true), revision = Shop.revision() }).ok)
    for _, text in ipairs({ "", all1440 }) do
        assert(cmd(boss, "admin.catalog", { action = "set", id = id, buybackSchedule = text, revision = Shop.revision() }).ok)
    end
    assert(cmd(boss, "admin.catalog", { action = "remove", ids = { id }, reason = "audit removal", revision = Shop.revision() }).ok)
    local entries = cmd(boss, "admin.auditFile", {}).entries
    local added, changed, scheduled, removed
    for _, row in ipairs(entries) do
        if row.action == "catalog" and row.target == id and not row.full then
            local detail = cmd(boss, "admin.auditDetail", { month = row.month, key = row.key })
            local full = detail.entries and detail.entries[1]
            if row.field == "add" then added = row.buybackSchedule == nil and full and full.buybackSchedule end
            if row.field == "buybackSchedule" and full and full.after == "" then
                changed = row.before == nil and row.after == nil and full.before
            elseif row.field == "buybackSchedule" and full and full.before == nil then
                scheduled = row.before == nil and row.after == nil and full.after
            end
            if row.field == "remove" then removed = row.before == nil and full and full.before end
        end
    end
    check(added == all1440, "BS-32: detail restores the schedule of a new product")
    check(changed == all1440 and scheduled == all1440, "BS-33: detail restores both directions of a switch between all day and scheduled")
    check(removed and string.find(removed, all1440, 1, true) ~= nil, "BS-34: detail restores the entire deleted product")
end)()

-- A new object on the same seat is a new login, not necessarily a new wallet.
;(function()
    local boss, _, buyer, start = fresh("bs-seat")
    SV.ShopBuybackPerAccountDaily, SV.ShopBuybackServerDaily = 5, 15
    assert(cmd(boss, "admin.catalog", { action = "add", id = "seat", item = "Base.Egg", qty = 1,
        enabled = false, buybackCap = 40, buybackSchedule = "0:20,720:20",
        prices = quote(10, 5), revision = Shop.revision() }).ok)
    local account = S.principal(buyer)
    legacyRoute("bs-alias", account)
    buyer.onlineId = 4
    local paid = sellOnce(buyer, "seat", "Base.Egg", 1, 1)
    local function replace(name)
        local p = fakePlayer(name)
        p.onlineId = 4
        ctx.setOnline({ boss, p })
        return p, cmd(p, "shop.list")
    end
    ctx.setNow(start + 43200000)
    local alias, shared = replace("bs-alias")
    local refused = sellOnce(alias, "seat", "Base.Egg", 1, 1)
    check(paid.ok and shared.account == account and shared.buyback.byCurrency.survivor.accountRemaining == 0
        and refused.error == "buyback_cap_account" and alias.inventory.count("Base.Egg") == 1
        and Shop.buybackSkuRoom("seat", ctx.now()) == 39,
        "BS-35: a legacy alias shares an exhausted wallet across noon without losing the refused item")
    local other, separate = replace(string.upper(account))
    local second = sellOnce(other, "seat", "Base.Egg", 1, 1)
    check(separate.account == string.upper(account) and separate.buyback.byCurrency.survivor.accountRemaining == 5
        and second.ok and second.balance == 5 and second.buyback.skuRemaining == 38,
        "BS-36: a case-distinct login on that seat spends its own budget but uses the shared stock")
    fire("OnServerStarted")
    local _, back = replace(account)
    local room = back.buyback.byCurrency.survivor
    check(back.account == account and room.accountRemaining == 0 and room.serverRemaining == 5
        and findRow(back, "seat").buybackRemaining == 38 and L.getBalance(account, "survivor").available == 5,
        "BS-37: switching back after restart restores the first wallet and both sales")
end)()

-- ===== 7. daily random buyback "R:minB:maxB:minQ:maxQ:start:end:gap" (BS-38..53) =====
local DAY = 86400000
local EX, EX_SP = "R:3:5:5:15:0:1439:120", { 3, 5, 5, 15, 0, 1439, 120 }

-- sp = { minB, maxB, minQ, maxQ, start, end, gap }; p = B.parse of today's "minute:lots,..."
local function fits(sp, p, cap)
    if not p or #p.minutes < sp[1] or #p.minutes > sp[2] or p.totals[#p.minutes] ~= cap then return false end
    for i, m in ipairs(p.minutes) do
        local q = p.totals[i] - (p.totals[i - 1] or 0)
        if q < sp[3] or q > sp[4] or m < sp[5] or m > sp[6] or (i > 1 and m - p.minutes[i - 1] < sp[7]) then return false end
    end
    return true
end

local function openAt(p, m)
    local open = 0
    for i, minute in ipairs(p.minutes) do if minute <= m then open = p.totals[i] end end
    return open
end

-- The sellable room follows today's table on every lot edge: closed a millisecond before, open on the minute.
local function followsTable(id, day, p, used)
    if not p then return false end
    for _, m in ipairs(p.minutes) do
        if m > 0 and Shop.buybackSkuRoom(id, day + m * 60000 - 1) ~= math.max(0, openAt(p, m - 1) - used) then return false end
        if Shop.buybackSkuRoom(id, day + m * 60000) ~= math.max(0, openAt(p, m) - used) then return false end
    end
    return true
end

local function today(admin, id, cap)
    local r = cmd(admin, "admin.catalog", { action = "schedule", id = id, revision = Shop.revision() })
    return r.buybackToday, r.buybackToday and B.parse(r.buybackToday, cap), r
end

local function holds(v, needle, seen)
    if type(needle) ~= "string" then return false end
    seen = seen or {}
    if type(v) == "string" then return string.find(v, needle, 1, true) ~= nil end
    if type(v) ~= "table" or seen[v] then return false end
    seen[v] = true
    for k, x in pairs(v) do
        if holds(k, needle, seen) or holds(x, needle, seen) then return true end
    end
    return false
end

local function noDetail(r)
    return r ~= nil and not (type(r.buybackToday) == "string" and r.buybackToday ~= "")
end

;(function()
    local ex, loose = B.random(EX, 40), B.random(EX)
    local function why(text, cap)
        local v, reason = B.random(text, cap)
        return v == nil and reason
    end
    local okEdges = ex ~= nil and ex.minB == 3 and ex.maxB == 5 and ex.minQ == 5 and ex.maxQ == 15
        and ex.start == 0 and ex.finish == 1439 and ex.gap == 120 and loose ~= nil and loose.gap == 120
        and B.RANDOM_MAX == 48 and B.random("R:48:48:1:1:0:1439:30", 48) ~= nil
        and why("R:49:49:1:1:0:1439:29", 49) == "range"
        and B.random("R:2:4:10:20:0:1439:60", 40) ~= nil   -- 40 is maxB*minQ and minB*maxQ at once
        and why("R:2:4:10:20:0:1439:60", 39) == "cap" and why("R:2:4:10:20:0:1439:60", 41) == "cap"
        and B.random("R:3:3:1:40:0:240:120", 40) ~= nil and why("R:3:3:1:40:0:239:120", 40) == "gap"
        and B.random("R:1:1:40:40:1439:1439:1", 40) ~= nil and why("R:2:2:20:20:600:600:1") == "gap"
        and B.RANDOM_MORE == -1 and B.RANDOM_LAST == -2
        and B.isRandom(B.RANDOM_MORE) and B.isRandom(B.RANDOM_LAST)
        and not B.isRandom(B.summary(1, 0, 40, false)) and not B.isRandom(nil)
        and B.next(B.RANDOM_MORE) == nil and B.next(B.RANDOM_LAST) == nil
    for _, text in ipairs({ "R:3:5:5:15:0:1439", "R:3:5:5:15:0:1439:120:1", "r:3:5:5:15:0:1439:120",
        "R:03:5:5:15:0:1439:120", "R:2:2:600000:700000:0:1439:120",
        " R:3:5:5:15:0:1439:120", "R:3:5:5:15:0:1439:1.5", "R:3:5:-5:15:0:1439:120", "R:0:5:5:15:0:1439:120",
        "R:5:3:5:15:0:1439:120", "R:1:1:0:15:0:1439:1", "R:1:1:1:1000001:0:1439:1", "R:1:1:40:40:0:1440:1",
        "R:1:1:40:40:0:1439:0", "R:1:1:40:40:0:1439:1440", "R:1:1:40:40:601:600:1", "0:20,720:20", "", 123 }) do
        if B.random(text) ~= nil then okEdges = false end
    end
    check(okEdges, "BS-38: B.random returns named bounds, enforces 48 lots, both cap ends, exact gap and start=end, names the failed rule and refuses malformed text")
end)()

;(function()
    local boss, mod, buyer, dayStart = fresh("bs-rand")
    local WIDE, WIDE_SP = "R:2:4:20:60:300:1200:60", { 2, 4, 20, 60, 300, 1200, 60 }
    writeCatalogFile({
        { id = "ra", item = "Base.Apple", qty = 1, category = "food", enabled = false, buybackCap = 40, buybackSchedule = EX, prices = quote(10, 5, true) },
        { id = "rb", item = "Base.Plank", qty = 1, category = "material", enabled = false, buybackCap = 40, buybackSchedule = EX, prices = quote(10, 5, true) },
        { id = "rw", item = "Base.Twine", qty = 1, category = "material", enabled = false, buybackCap = 100, buybackSchedule = WIDE, prices = quote(10, 1, true) },
    })
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    local okDays, counts, sameDays = true, {}, 0
    local textW, pW
    for d = 0, 11 do
        local day = dayStart + d * DAY
        ctx.setNow(math.max(ctx.now(), day))
        local ta, pa, ra = today(boss, "ra", 40)
        local tb, pb = today(boss, "rb", 40)
        textW, pW = today(boss, "rw", 100)
        local rowW = findRow(Shop.snapshot(buyer:getUsername(), day), "rw")
        local lastW = findRow(Shop.snapshot(buyer:getUsername(), day + (pW and pW.minutes[#pW.minutes] or 0) * 60000), "rw")
        okDays = okDays and ra.buybackSchedule == EX and tostring(ra.day) == tostring(R.dayKey(day))
            and fits(EX_SP, pa, 40) and fits(EX_SP, pb, 40) and fits(WIDE_SP, pW, 100)
            and followsTable("ra", day, pa, 0) and followsTable("rb", day, pb, 0) and followsTable("rw", day, pW, 0)
            and rowW ~= nil and rowW.bs == B.RANDOM_MORE and rowW.buybackRemaining == 0
            and lastW ~= nil and lastW.bs == B.RANDOM_LAST and lastW.buybackRemaining == 100
        if pa and pb then counts[#pa.minutes], counts[#pb.minutes] = true, true end
        if ta == tb then sameDays = sameDays + 1 end
    end
    check(okDays, "BS-39: over 12 reward days each product's table keeps lot count, lot size, window and gap, sums to its own cap, and drives the sellable room on every lot edge")
    check(counts[3] and counts[4] and counts[5] and sameDays <= 1,
        "BS-40: the lot count varies over the whole 3..5 range and two products with the same rule get their own tables")

    local list = cmd(buyer, "shop.list")
    local cand = cmd(buyer, "shop.candidates", { id = "rw", currency = "survivor" })
    local early = sellOnce(buyer, "rw", "Base.Twine", 1, 1)   -- 00:00 is before the 05:00 window
    local userSched = cmd(buyer, "admin.catalog", { action = "schedule", id = "rw", revision = Shop.revision() })
    local modToday = today(mod, "rw", 100)
    local seed = ctx.files()[Shop.SEED_FILE] and ctx.files()[Shop.SEED_FILE].lines[1]
    local row = findRow(list, "rw")
    local leaks = false
    for _, reply in ipairs({ list, cand, early, userSched }) do
        if holds(reply, textW) or holds(reply, WIDE) or holds(reply, EX) or holds(reply, "buybackToday") then leaks = true end
    end
    check(type(textW) == "string" and not leaks and row ~= nil and row.buybackSchedule == nil and B.isRandom(row.bs)
        and early.ok == false and early.error == "buyback_cap_sku"
        and userSched.ok == false and userSched.error == "forbidden" and noDetail(userSched)
        and modToday == textW and type(seed) == "string"
        and not holds(ctx.store(), seed) and not holds(ctx.store(), textW),
        "BS-41: players never receive the rule, today's table or the next lot; a read-only manager sees it; ModData holds neither the seed nor the table")
end)()

;(function()
    local boss, _, buyer, dayStart = fresh("bs-rstable")
    local savedCatAcct, savedCatSrv = SV.ShopCatBuybackPerAccountDaily, SV.ShopCatBuybackServerDaily
    local both = { survivor = { price = 10, bidPrice = 5, buyback = true }, cat = { price = 10, bidPrice = 5, buyback = true } }
    assert(cmd(boss, "admin.catalog", { action = "add", id = "rs", item = "Base.Apple", qty = 1, enabled = false,
        buybackCap = 40, buybackSchedule = EX, prices = both, revision = Shop.revision() }).ok)
    local t0, p0 = today(boss, "rs", 40)
    assert(p0 and #p0.minutes >= 3, "example table")
    ctx.setNow(dayStart + p0.minutes[2] * 60000)
    local used = p0.totals[2]
    local soldOpen = sellShares(buyer, "rs", "Base.Apple", 1, used)
    local ALT, ALT_SP = "R:2:4:10:20:0:1439:60", { 2, 4, 10, 20, 0, 1439, 60 }
    local alt = cmd(boss, "admin.catalog", { action = "set", id = "rs", buybackSchedule = ALT, revision = Shop.revision() })
    local _, p2, r2 = today(boss, "rs", 40)
    local okAlt = alt.ok and fits(ALT_SP, p2, 40) and r2.buybackUsed == used and followsTable("rs", dayStart, p2, used)
    local back = cmd(boss, "admin.catalog", { action = "set", id = "rs", buybackSchedule = EX, revision = Shop.revision() })
    local tBack = today(boss, "rs", 40)
    check(soldOpen and okAlt and back.ok and tBack == t0 and followsTable("rs", dayStart, p0, used),
        "BS-42: changing the rule after sales builds a table that fits the new rule, keeps today's sold count and opens only above it; restoring the rule restores the table")

    fire("OnServerStarted")
    local tRestart = today(boss, "rs", 40)
    local rel = cmd(boss, "admin.catalog", { action = "reload" })
    local tReload = today(boss, "rs", 40)
    local reloadFollows = followsTable("rs", dayStart, p0, used)
    -- Roll back the shop's read time, not the command cooldown clock.
    local earlier = dayStart + p0.minutes[1] * 60000
    local tBackClock = Shop.scheduleDetail("rs", Shop.revision(), earlier).buybackToday
    local roomBack = Shop.buybackSkuRoom("rs", earlier)
    ctx.setNow(dayStart + DAY)
    local _, p1 = today(boss, "rs", 40)
    local rPrev = Shop.scheduleDetail("rs", Shop.revision(), dayStart + 1000)
    check(tRestart == t0 and rel.ok and tReload == t0 and reloadFollows and tBackClock == t0 and roomBack == 0
        and fits(EX_SP, p1, 40) and rPrev.buybackToday == t0 and tostring(rPrev.day) == tostring(R.dayKey(dayStart)),
        "BS-43: a restart, a same-content reload and clock rollbacks within and across the reset all return the same day's identical table and never a negative room")

    SV.ShopBuybackPerAccountDaily = 10
    SV.ShopCatBuybackPerAccountDaily, SV.ShopCatBuybackServerDaily = 100, 100
    local other = fakePlayer("bs-rstable-other"); other.x, other.y = 101, 200; other.inventory = fakeInventory(50)
    ctx.setOnline({ boss, buyer, other })
    ctx.setNow(dayStart + DAY + (p1 and p1.minutes[#p1.minutes] or 1439) * 60000)
    local s1 = sellOnce(buyer, "rs", "Base.Apple", 1, 2)
    local s2 = sellOnce(buyer, "rs", "Base.Apple", 1, 1)
    local s3 = sellOnce(buyer, "rs", "Base.Apple", 1, 1, "cat")
    local s4 = sellOnce(other, "rs", "Base.Apple", 1, 1)
    check(s1.ok and s2.ok == false and s2.error == "buyback_cap_account"
        and s3.ok and s3.currency == "cat" and L.getBalance(buyer:getUsername(), "cat").available == 5
        and s4.ok and Shop.buybackSkuRoom("rs", ctx.now()) == 36
        and cmd(buyer, "shop.list").buyback.byCurrency.survivor.accountRemaining == 0,
        "BS-44: random lots keep the personal coin cap per currency and one shared product stock across players")
    SV.ShopCatBuybackPerAccountDaily, SV.ShopCatBuybackServerDaily = savedCatAcct, savedCatSrv
end)()

;(function()
    local boss, _, buyer, dayStart = fresh("bs-rpush")
    assert(cmd(boss, "admin.catalog", { action = "add", id = "rp", item = "Base.Twine", qty = 1, enabled = false,
        buybackCap = 100, buybackSchedule = "R:2:4:20:60:300:1200:60", prices = quote(10, 1, true), revision = Shop.revision() }).ok)
    local function firstLot(day)
        ctx.setNow(math.max(ctx.now(), day))
        local text, p = today(boss, "rp", 100)
        local at = day + assert(p, "rp table").minutes[1] * 60000
        ctx.setNow(at - 1)
        fire("OnTickEvenPaused")
        local from = #ctx.sent() + 1
        fire("OnTickEvenPaused")
        local before = countPushes(buyer, from)
        ctx.setNow(at)
        from = #ctx.sent() + 1
        fire("OnTickEvenPaused")
        local n, push = countPushes(buyer, from)
        from = #ctx.sent() + 1
        ctx.setNow(at + 1000)
        fire("OnTickEvenPaused")
        local row = push and findRow(push, "rp")
        return before == 0 and n == 1 and countPushes(buyer, from) == 0 and row ~= nil
            and row.buybackRemaining == p.totals[1] and row.bs == B.RANDOM_MORE and row.buybackSchedule == nil
            and not holds(push, text)
    end
    check(firstLot(dayStart) and firstLot(dayStart + DAY),
        "BS-45: each day's first random lot sends exactly one shop.slots push without the table, and none before or again")
end)()

;(function()
    local boss = fresh("bs-rbatch")
    writeCatalogFile({
        { id = "a40", item = "Base.Apple", qty = 1, category = "food", enabled = false, buybackCap = 40, prices = quote(10, 5, true) },
        { id = "a60", item = "Base.Egg", qty = 1, category = "food", enabled = false, buybackCap = 60, prices = quote(10, 5, true) },
        { id = "a80", item = "Base.Plank", qty = 1, category = "material", enabled = false, buybackCap = 80, prices = quote(10, 5, true) },
    })
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    local MIX, MIX_SP = "R:2:4:5:30:0:1439:60", { 2, 4, 5, 30, 0, 1439, 60 }
    local before, rev = fileText(), Shop.revision()
    local oneBad = cmd(boss, "admin.catalog", { action = "batch", ids = { "a40", "a60", "a80" }, fields = { buybackTimes = MIX }, revision = rev })
    local withCap = cmd(boss, "admin.catalog", { action = "batch", ids = { "a40", "a60" }, fields = { buybackTimes = MIX, buybackCap = 40 }, revision = rev })
    local untouched = fileText() == before and Shop.revision() == rev
    local good = cmd(boss, "admin.catalog", { action = "batch", ids = { "a40", "a60" }, fields = { buybackTimes = MIX }, revision = rev })
    local _, p40, r40 = today(boss, "a40", 40)
    local _, p60, r60 = today(boss, "a60", 60)
    local _, _, r80 = today(boss, "a80", 80)
    check(oneBad.ok == false and oneBad.error == "invalid_args" and oneBad.extra ~= nil and oneBad.extra.id == "a80"
        and withCap.ok == false and withCap.error == "invalid_args" and untouched
        and good.ok and r40.buybackSchedule == MIX and r60.buybackSchedule == MIX and r80.buybackSchedule == ""
        and fits(MIX_SP, p40, 40) and fits(MIX_SP, p60, 60),
        "BS-46: a batch rule is checked against each product's own cap: one misfit or an added cap refuses the whole batch unchanged, otherwise each sums to its own cap")

    local function set(id, text, cap)
        return cmd(boss, "admin.catalog", { action = "set", id = id, buybackSchedule = text, buybackCap = cap, revision = Shop.revision() })
    end
    local ok48 = set("a60", "R:48:48:1:1:0:1439:30", 48).ok
    local _, p48 = today(boss, "a60", 48)
    local okEnds = set("a40", "R:2:4:10:20:0:1439:60").ok
    local _, pEnds = today(boss, "a40", 40)
    local okGap = set("a40", "R:3:3:1:40:0:240:120").ok
    local _, pGap = today(boss, "a40", 40)
    local okLate = set("a40", "R:1:1:40:40:1439:1439:1").ok
    local tLate = today(boss, "a40", 40)
    local day = R.dayStartMs(ctx.now())
    local lateRoom = Shop.buybackSkuRoom("a40", day + 1439 * 60000 - 1) == 0 and Shop.buybackSkuRoom("a40", day + 1439 * 60000) == 40
    local before2, rev2 = fileText(), Shop.revision()
    local refused = true
    for _, c in ipairs({ { "a60", "R:49:49:1:1:0:1439:29", 49 }, { "a40", nil, 41 }, { "a40", nil, 39 },
        { "a40", "R:3:3:1:40:0:239:120" }, { "a40", "R:2:2:20:20:600:600:1" }, { "a40", "R:2:4:10:20:0:1439:60", 41 } }) do
        local r = set(c[1], c[2], c[3])
        if r.ok ~= false or r.error ~= "invalid_args" or not r.extra or r.extra.field ~= "buybackSchedule" then refused = false end
    end
    check(ok48 and fits({ 48, 48, 1, 1, 0, 1439, 30 }, p48, 48) and okEnds and fits({ 2, 4, 10, 20, 0, 1439, 60 }, pEnds, 40)
        and okGap and pGap ~= nil and #pGap.minutes == 3 and pGap.minutes[1] == 0 and pGap.minutes[2] == 120 and pGap.minutes[3] == 240
        and okLate and tLate == "1439:40" and lateRoom
        and refused and fileText() == before2 and Shop.revision() == rev2,
        "BS-47: the server accepts 48 lots, a cap at both ends, a window exactly (n-1)*gap and start=end=23:59, and refuses 49 lots, a cap one past either end, a short window and start=end with two lots without changes")
end)()

;(function()
    local realUuid, realReader = getRandomUUID, getFileReader
    local uuids = {}
    getRandomUUID = function()
        local u = realUuid()
        uuids[#uuids + 1] = u
        return u
    end
    local boss, _, buyer, dayStart = fresh("bs-seed")
    local missingFirst = ctx.files()[Shop.SEED_FILE] == nil and #uuids == 0
    assert(cmd(boss, "admin.catalog", { action = "add", id = "sd", item = "Base.Apple", qty = 1, enabled = false,
        buybackCap = 40, buybackSchedule = EX, prices = quote(10, 5, true), revision = Shop.revision() }).ok)
    local t0 = today(boss, "sd", 40)
    local f = ctx.files()[Shop.SEED_FILE]
    local line = f and f.lines[1]
    fire("OnServerStarted")
    local tAgain = today(boss, "sd", 40)
    check(missingFirst and type(t0) == "string" and f ~= nil and #f.lines == 1 and #uuids == 1 and line == uuids[1]
        and string.match(line, "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
        and not string.find(line, "%u") and tAgain == t0 and #uuids == 1,
        "BS-48: a missing seed file is created as one lowercase UUID v4 line from getRandomUUID and a restart reuses it")

    local endOfDay = dayStart + 1439 * 60000
    local function refusedWith(lines)
        if lines then ctx.files()[Shop.SEED_FILE] = { lines = lines, opens = 0 } end
        local copyLines = table.concat(ctx.files()[Shop.SEED_FILE].lines, "\n")
        fire("OnServerStarted")
        ctx.setNow(endOfDay)
        local _, _, r = today(boss, "sd", 40)
        local n, bal = buyer.inventory.count("Base.Apple"), L.getBalance(buyer:getUsername(), "survivor").available
        local sell = sellOnce(buyer, "sd", "Base.Apple", 1, 1)
        local ok = noDetail(r) and sell.ok == false and buyer.inventory.count("Base.Apple") == n + 1
            and L.getBalance(buyer:getUsername(), "survivor").available == bal
            and Shop.sku("sd") == nil and r.ok == false and sell.error == "unknown_sku"
            and Shop.fileStatus().errorCode == "buyback_seed" and Shop.fileStatus().loadedAt == 0
            and table.concat(ctx.files()[Shop.SEED_FILE].lines, "\n") == copyLines and #uuids == 1
        return ok
    end
    check(refusedWith({ "not-a-uuid" }) and refusedWith({}) and refusedWith({ line, line })
        and refusedWith({ string.upper(line) }),
        "BS-49: startup refuses the catalog on a malformed, empty, two-line or uppercase seed, reports the seed error and never overwrites it")

    ctx.files()[Shop.SEED_FILE] = { lines = { line }, opens = 0 }
    getFileReader = function(path, create)
        if path == Shop.SEED_FILE then error("read failed") end
        return realReader(path, create)
    end
    local unreadable = refusedWith(nil)
    getFileReader = realReader
    local pending = Shop.SEED_FILE .. ".pending.json"
    ctx.files()[Shop.SEED_FILE] = nil
    local function missingWithJournal(lines)
        ctx.files()[pending] = { lines = lines, opens = 0 }
        fire("OnServerStarted")
        return Shop.fileStatus().errorCode == "buyback_seed" and not Shop.sku("sd")
            and not ctx.files()[Shop.SEED_FILE] and #uuids == 1
    end
    local protected = missingWithJournal({}) and missingWithJournal({ "previous-lines=0", line })
    ctx.files()[pending] = { lines = {}, opens = 0 }
    ctx.files()[Shop.SEED_FILE] = { lines = { line }, opens = 0 }
    fire("OnServerStarted")
    check(unreadable and protected and today(boss, "sd", 40) == t0 and #uuids == 1,
        "BS-50: startup never rerolls an unreadable seed or a missing seed with an empty or unfinished journal; restoring it restores the draw")
    getRandomUUID = realUuid
end)()

;(function()
    local boss, _, buyer, day = fresh("bs-outage")
    local add = { action = "add", id = "rush", item = "Base.Bandage", qty = 1, enabled = false, buybackCap = 40,
        buybackSchedule = "R:1:1:40:40:1439:1439:1", prices = quote(10, 5, true), revision = Shop.revision() }
    local before, rev = fileText(), Shop.revision()
    ctx.files()[Shop.SEED_FILE] = { lines = { "damaged" }, opens = 0 }
    local refused = cmd(boss, "admin.catalog", copy(add))
    local unchanged = fileText() == before and Shop.revision() == rev
    writeCatalogFile({ { id = add.id, item = add.item, qty = 1, category = "medical", enabled = false,
        buybackCap = 40, buybackSchedule = add.buybackSchedule, prices = add.prices } })
    local hot = cmd(boss, "admin.catalog", { action = "reload" })
    check(refused.error == "buyback_seed" and unchanged and hot.error == "buyback_seed" and hot.file.loadedAt > 0
        and hot.file.path == Shop.SEED_FILE and hot.count > 0 and Shop.revision() == rev and not Shop.sku("rush")
        and Shop.snapshot(buyer:getUsername(), day).file == nil,
        "BS-51: a failed seed preparation names the seed, prevents a draft write and keeps the last good catalog on reload")
    ctx.files()[Shop.SEED_FILE] = nil
    local manager = cmd(boss, "admin.catalog", { action = "reload" })
    local list = cmd(buyer, "shop.list")
    local public = findRow(list, "rush")
    check(manager.ok and manager.file and list.file == nil and findRow(manager, "rush").buybackCap == 40 and public and public.buybackCap == nil
        and public.buybackRemaining == 0 and public.bs == B.RANDOM_MORE,
        "BS-52: only the admin catalog reveals the daily total of a single hidden release")
    ctx.setNow(day + 1439 * 60000)
    proofSettle()
    local restored = copy(ctx.store()[EC.MODDATA_KEY])
    local sold = sellOnce(buyer, "rush", "Base.Bandage", 1, 1)
    proofSettle()
    ctx.store()[EC.MODDATA_KEY] = restored
    local key = ctx.files()[Shop.SEED_FILE]
    ctx.files()[Shop.SEED_FILE] = { lines = {}, opens = 0 }
    ctx.setNow(day + DAY + 60000)
    fire("OnServerStarted")
    local login = buyer:getUsername()
    cmd(buyer, "hello")
    proofPump(login)
    local paid = L.getBalance(login, "survivor").available
    ctx.files()[Shop.SEED_FILE] = key
    local fixed = cmd(boss, "admin.catalog", { action = "reload" })
    cmd(buyer, "hello")
    proofPump(login)
    local room = Shop.buybackRoom(login, "rush", day + DAY + 1439 * 60000, "survivor")
    check(sold.ok and paid == 5 and fixed.ok and L.getBalance(login, "survivor").available == 5
        and room.sku == 39 and room.account == 99995 and room.server == 999995,
        "BS-53: a repayment while the catalog is unavailable charges the receipt's SKU once on the repayment day")
end)()

-- ===== 8. the sale side: daily random restock, the per-player limit and its notices (RK-1..26) =====
local RULE, RULE_SP = "R:3:5:3:8:60:1380:60", { 3, 5, 3, 8, 60, 1380, 60 }
local MIN = 60000

local function restockToday(admin, id, cap)
    local r = cmd(admin, "admin.catalog", { action = "schedule", id = id, revision = Shop.revision() })
    return r.restockToday, r.restockToday and B.parse(r.restockToday, cap), r
end

local function rich(...)
    for i, p in ipairs({ ... }) do
        local name = S.principal(p)
        for _, cur in ipairs({ "survivor", "cat" }) do
            assert(L.credit(name, cur, 100000, "SYSTEM_MINT", { requestId = "rk-" .. name .. cur .. serial .. i, reasonCode = "t", kind = "admin_adjust" }).ok)
        end
    end
end

local function buy(p, id, count, currency)
    return cmd(p, "shop.buy", { id = id, count = count or 1, currency = currency or "survivor", revision = Shop.revision(), acceptMail = true })
end

-- One SKU a restock deals out: 20 lots a day server-wide, at most `each` for one player.
local function stocked(tag, over)
    local boss, mod, buyer, day = fresh(tag)
    local other = fakePlayer(tag .. "-other"); other.x, other.y = 101, 200; other.inventory = fakeInventory(500)
    ctx.setOnline({ boss, mod, buyer, other })
    local args = { action = "add", id = "rk", item = "Base.Twine", qty = 1, dailyCap = 20, dailyCapScope = "global",
        restockSchedule = RULE, prices = quote(10, 5, false), revision = Shop.revision() }
    for k, v in pairs(over or {}) do args[k] = v end
    assert(cmd(boss, "admin.catalog", args).ok, tag)
    rich(buyer, other)
    return boss, buyer, other, day
end

local function rowFor(p, id, ms) return findRow(Shop.snapshot(S.principal(p), ms or ctx.now()), id or "rk") end

-- Every message of one kind since `from`, optionally one player's.
local function heard(command, from, p)
    local out = {}
    local sent = ctx.sent()
    for i = from, #sent do
        if sent[i].command == command and (p == nil or sent[i].player == p) then out[#out + 1] = sent[i].args end
    end
    return out
end

local function tickAt(ms)
    ctx.setNow(ms)
    local from = #ctx.sent() + 1
    fire("OnTickEvenPaused")
    return from
end

;(function()
    local boss = fresh("rk-off")
    local start = fileText()
    local base = { action = "add", id = "rk", item = "Base.Twine", qty = 1, dailyCap = 20, dailyCapScope = "global",
        prices = quote(10, 5, false), revision = Shop.revision() }
    assert(cmd(boss, "admin.catalog", base).ok)
    local plain = fileText()
    local function set(fields)
        fields.action, fields.id, fields.revision = "set", "rk", Shop.revision()
        return cmd(boss, "admin.catalog", fields)
    end
    local on = set({ perPlayerCap = 2, restockSchedule = RULE })
    local written = fileText()
    local off = set({ perPlayerCap = 0, restockSchedule = "" })
    local list = cmd(boss, "shop.list")
    local extra = false
    for _, it in ipairs(list.items) do
        if it.rs ~= nil or it.perPlayerCap ~= nil then extra = true end
    end
    check(not holds({ start }, "restock") and not holds({ start }, "perPlayerCap") and ctx.files()[Shop.SEED_FILE] ~= nil
        and on.ok and holds({ written }, RULE) and holds({ written }, '"perPlayerCap":2') and off.ok and fileText() == plain and not extra,
        "RK-1: the default catalog uses neither new field, switching both on and off again leaves the file byte for byte as it was, and rows without them carry nothing new")

    -- what is refused, with the code the editor words, and nothing written
    local before, rev = fileText(), Shop.revision()
    local wrong = {}
    local function refused(label, args, code, id)
        args.id = args.action ~= "batch" and (args.id or "rk") or nil
        if args.revision == nil then args.revision = rev elseif args.revision == false then args.revision = nil end
        local r = cmd(boss, "admin.catalog", args)
        local got = r.error == "invalid_args" and (r.extra and r.extra.code or "invalid_args") or r.error
        if r.ok or got ~= code or (id and r.extra.id ~= id) then wrong[#wrong + 1] = label .. "=" .. tostring(got) end
    end
    refused("each on a per-player row", { action = "set", dailyCapScope = "player", perPlayerCap = 2 }, "needs_global")
    refused("restock on a lifetime row", { action = "set", dailyCapScope = "lifetime", restockSchedule = RULE }, "needs_global")
    refused("no daily limit", { action = "set", dailyCap = 0, restockSchedule = RULE }, "invalid_schedule")
    refused("limit under the range", { action = "set", dailyCap = 14, restockSchedule = RULE }, "invalid_schedule")
    refused("limit over the range", { action = "set", dailyCap = 25, restockSchedule = RULE }, "invalid_schedule")
    refused("fixed times", { action = "set", restockSchedule = "0:10,60:10" }, "invalid_schedule")
    refused("not text", { action = "set", restockSchedule = 5 }, "invalid_args")
    refused("no revision", { action = "set", restockSchedule = RULE, revision = false }, "catalog_stale")
    refused("no revision to clear", { action = "set", restockSchedule = "", revision = false }, "catalog_stale")
    for _, bad in ipairs({ -1, 1.5, "2", Shop.CAP_MAX + 1 }) do
        refused("each " .. tostring(bad), { action = "set", perPlayerCap = bad }, "invalid_args")
    end
    refused("new row", { action = "add", id = "rk2", item = "Base.Nails", qty = 1, perPlayerCap = 1, prices = quote(5, 1, false) }, "needs_global")
    refused("one row of a batch", { action = "batch", ids = { "rk", "bandage" }, fields = { restockSchedule = RULE } }, "needs_global", "bandage")
    refused("batch without a revision", { action = "batch", ids = { "rk" }, fields = { restockSchedule = RULE }, revision = false }, "catalog_stale")
    check(#wrong == 0 and fileText() == before and Shop.revision() == rev,
        "RK-2: a per-player limit or a restock off a server-wide limit, a limit the draw cannot reach, fixed times, bad numbers and a missing revision are refused by their code with nothing written: " .. table.concat(wrong, ", "))

    local whole = cmd(boss, "admin.catalog", { action = "batch", ids = { "rk", "bandage" }, revision = rev,
        fields = { dailyCap = 16, dailyCapScope = "global", restockSchedule = RULE, perPlayerCap = 2 } })
    local still = set({ dailyCap = 20 })
    local misfit = set({ dailyCap = 30 })
    local away = set({ dailyCapScope = "player" })
    local cleared = set({ dailyCapScope = "player", perPlayerCap = 0, restockSchedule = "" })
    -- the shared audit ring reaches every reader: it names the change but not the hidden numbers
    local told, named = false, false
    for _, e in ipairs(X.auditEntries(50)) do
        if e.target == "rk" and (e.field == "restockSchedule" or e.field == "dailyCap") then
            named = true
            if e.before ~= nil or e.after ~= nil then told = true end
        end
    end
    check(named and not told and whole.ok and Shop.sku("bandage").dailyCap == 16 and Shop.sku("bandage").perPlayerCap == 2 and rowFor(boss, "bandage").rs ~= nil
        and still.ok and misfit.error == "invalid_args" and misfit.extra.code == "invalid_schedule"
        and away.error == "invalid_args" and away.extra.code == "needs_global" and cleared.ok and rowFor(boss, "rk").rs == nil,
        "RK-3: one batch sets the scope, the limit and the restock together; a later limit is taken while the draw still reaches it and refused once it does not; leaving the server-wide scope has to clear both; the audit list names these changes without their values")
    -- the file behind it keeps them: the list says a line is not whole, its detail is
    assert(cmd(boss, "admin.catalog", { action = "add", id = "rk3", item = "Base.Nails", qty = 1, dailyCap = 20, dailyCapScope = "global",
        restockSchedule = RULE, prices = quote(5, 1, false), revision = Shop.revision() }).ok)
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk3", dailyCap = 21, revision = Shop.revision() }).ok)
    assert(cmd(boss, "admin.catalog", { action = "remove", ids = { "rk3" }, reason = "rk", revision = Shop.revision() }).ok)
    local shown, whole3 = {}, {}
    for _, e in ipairs(cmd(boss, "admin.auditFile", {}).entries) do
        if e.target == "rk3" then
            local detail = cmd(boss, "admin.auditDetail", { month = e.month, key = e.key }).entries[1]
            shown[e.field] = e.full == false and not holds({ EC.jsonEncode(e) }, "R:3:5") and e.before == nil and e.after == nil and e.hidden == nil
            whole3[e.field] = detail.full == true and (detail.restockSchedule == RULE
                or detail.before == 20 and detail.after == 21 or type(detail.before) == "string" and holds({ detail.before }, RULE))
        end
    end
    check(shown.add and shown.dailyCap and shown.remove and whole3.add and whole3.dailyCap and whole3.remove,
        "RK-21: the audit page's list names a restocked product's rule, daily total and removal without the values, and the detail has them")
end)()

;(function()
    -- the seed: made by the first random rule of either direction, and never guessed at
    local boss = fresh("rk-seed")
    writeCatalogFile({ { id = "rk", item = "Base.Twine", qty = 1, category = "material", dailyCap = 20, dailyCapScope = "global",
        prices = quote(10, 5, false) } })
    ctx.files()[Shop.SEED_FILE] = nil
    fire("OnServerStarted")
    local none = ctx.files()[Shop.SEED_FILE] == nil
    local made = cmd(boss, "admin.catalog", { action = "set", id = "rk", restockSchedule = RULE, revision = Shop.revision() })
    local seeded = ctx.files()[Shop.SEED_FILE] ~= nil and #ctx.files()[Shop.SEED_FILE].lines == 1
    local t0 = restockToday(boss, "rk", 20)
    fire("OnServerStarted")
    local again = restockToday(boss, "rk", 20)
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", restockSchedule = "", revision = Shop.revision() }).ok)
    local before, rev = fileText(), Shop.revision()
    ctx.files()[Shop.SEED_FILE] = { lines = { "damaged" }, opens = 0 }
    fire("OnServerStarted")   -- the seed is read once per start
    local refused = cmd(boss, "admin.catalog", { action = "set", id = "rk", restockSchedule = RULE, revision = rev })
    check(none and made.ok and seeded and type(t0) == "string" and again == t0 and refused.error == "buyback_seed"
        and fileText() == before and Shop.revision() == rev,
        "RK-4: the first sale restock makes the seed file, a restart draws the same table, and a damaged seed refuses the rule with nothing written")
end)()

;(function()
    -- one SKU, both directions: two tables, and the buyback's is the one it always had
    local boss, _, _, day = fresh("rk-both")
    assert(cmd(boss, "admin.catalog", { action = "add", id = "rk", item = "Base.Twine", qty = 1, buybackCap = 20,
        buybackSchedule = RULE, prices = quote(10, 5, true), revision = Shop.revision() }).ok)
    local alone = today(boss, "rk", 20)
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", dailyCap = 20, dailyCapScope = "global",
        restockSchedule = RULE, revision = Shop.revision() }).ok)
    local bought, _, detail = today(boss, "rk", 20)
    local different, fine, tables = false, true, {}
    for d = 0, 11 do
        local at = day + d * DAY
        local det = Shop.scheduleDetail("rk", Shop.revision(), at)
        local p = B.parse(det.restockToday, 20)
        if det.restockToday ~= det.buybackToday then different = true end
        tables[det.restockToday] = true
        if not fits(RULE_SP, p, 20) then fine = false end
        for i, m in ipairs(p and p.minutes or {}) do
            local was = Shop.snapshot("rk-both-buyer", at + m * MIN - 1)
            local now = Shop.snapshot("rk-both-buyer", at + m * MIN)
            local a, z = findRow(was, "rk"), findRow(now, "rk")
            if a.remaining ~= (p.totals[i - 1] or 0) or z.remaining ~= p.totals[i] or a.rs ~= B.RANDOM_MORE
                or z.rs ~= (i == #p.minutes and B.RANDOM_LAST or B.RANDOM_MORE) then fine = false end
        end
    end
    check(alone == bought and detail.buybackSchedule == RULE and detail.restockSchedule == RULE and different
        and fine and EC.countKeys(tables) > 6,
        "RK-5: a sale restock leaves the same product's buyback draw as it was and draws its own; over 12 days each table adds up to the limit and the shelf follows it to the millisecond, starting empty again every day")
end)()

;(function()
    local boss, buyer, other, day = stocked("rk-hide", { perPlayerCap = 4 })
    local text, p = restockToday(boss, "rk", 20)
    local wide = holds({ text }, ":")
    ctx.setNow(day + p.minutes[1] * MIN)
    local from = #ctx.sent() + 1
    local list = cmd(buyer, "shop.list")
    local bought = buy(buyer, "rk", 1)
    local refused = buy(buyer, "rk", 9)
    local peek = cmd(buyer, "admin.catalog", { action = "schedule", id = "rk", revision = Shop.revision() })
    tickAt(day + p.minutes[2] * MIN)
    local leaks = {}
    for i = from, #ctx.sent() do
        local s = ctx.sent()[i]
        if s.player == buyer or s.player == other then
            if holds(s.args, text) or holds(s.args, RULE) or holds(s.args, "restockToday") or holds(s.args, "restockSchedule") then
                leaks[#leaks + 1] = s.command
            end
            local row = type(s.args.items) == "table" and (s.command == "shop.list" or s.command == "shop.slots") and findRow(s.args, "rk")
            if row and (row.dailyCap ~= nil or row.used ~= nil) then leaks[#leaks + 1] = s.command .. " row" end
            if (s.command == "shop.stock" or s.command == "shop.buy") and s.args.used ~= nil then leaks[#leaks + 1] = s.command .. " used" end
        end
    end
    local row, admin = findRow(list, "rk"), findRow(cmd(boss, "admin.catalog", { action = "read" }), "rk")
    check(wide and #leaks == 0 and row.remaining == p.totals[1] and row.rs == B.RANDOM_MORE and row.perPlayerCap == 4 and row.mine == 0
        and bought.ok and bought.mine == 1 and bought.remaining == p.totals[1] - 1 and refused.error == "player_cap"
        and peek.error == "forbidden" and peek.restockToday == nil
        and admin.dailyCap == 20 and admin.used == 1 and admin.remaining == p.totals[2] - 1 and admin.mine == nil
        and not holds(ctx.store(), text) and not holds(ctx.store(), RULE),
        "RK-6: no player message carries the day's total, what the server sold of it, the rule or the table; the administrator's own copy does; world data holds neither rule nor table: " .. table.concat(leaks, ", "))
end)()

;(function()
    -- two buyers, one lot left
    local boss, buyer, other, day = stocked("rk-race")
    local _, p = restockToday(boss, "rk", 20)
    ctx.setNow(day + p.minutes[1] * MIN - 5000)
    local early = buy(buyer, "rk", 1)
    ctx.setNow(day + p.minutes[1] * MIN)
    local first = buy(buyer, "rk", p.totals[1] - 1)
    local cash, owed = L.getBalance(S.principal(other), "survivor").available, M.unclaimed(S.principal(other))
    local serialBefore = L.getBalance(Shop.BURN_ACCOUNT, "survivor").available
    local won = buy(buyer, "rk", 1)
    local lost = buy(other, "rk", 1)
    local row = rowFor(other)
    check(early.error == "restock_wait" and first.ok and won.ok and lost.ok == false and lost.error == "restock_wait"
        and lost.remaining == 0 and lost.mine == 0 and L.getBalance(S.principal(other), "survivor").available == cash
        and L.getBalance(Shop.BURN_ACCOUNT, "survivor").available == serialBefore + 10
        and M.unclaimed(S.principal(other)) == owed and other.inventory.count("Base.Twine") == 0 and row.remaining == 0 and row.mine == 0,
        "RK-7: of two buyers after the last lot of a restock one gets it; the other is refused with no coin moved, no letter and no share counted")
    -- the last restock of the day sold out
    ctx.setNow(day + p.minutes[#p.minutes] * MIN)
    local rest = 20 - p.totals[1]
    while rest > 0 do
        local n = math.min(rest, Shop.countMax())
        assert(buy(buyer, "rk", n).ok)
        rest = rest - n
    end
    local gone = buy(other, "rk", 1)
    local closed = rowFor(other)
    ctx.setNow(day + DAY + 1000)
    local nextDay = rowFor(other)
    check(gone.error == "daily_cap" and closed.remaining == 0 and closed.rs == B.RANDOM_LAST
        and nextDay.remaining == 0 and nextDay.rs == B.RANDOM_MORE and Shop.used("x", "rk", ctx.now()) == 0,
        "RK-8: once the day's last restock is gone the refusal is the daily limit, and the next day starts empty with restocks to come")
end)()

;(function()
    -- what never counts against the shelf or the player: a resend, another order under the same id, a refused payment
    local boss, buyer, _, day = stocked("rk-idem", { perPlayerCap = 3 })
    local _, p = restockToday(boss, "rk", 20)
    ctx.setNow(day + p.minutes[1] * MIN)
    local order = { id = "rk", count = 2, currency = "survivor", revision = Shop.revision(), acceptMail = true, requestId = "rk-one" }
    local first = cmd(buyer, "shop.buy", copy(order))
    local again = cmd(buyer, "shop.buy", copy(order))
    local changed = copy(order); changed.count = 1
    local conflict = cmd(buyer, "shop.buy", changed)
    local poor = fakePlayer("rk-idem-poor"); poor.x, poor.y = 101, 200; poor.inventory = fakeInventory(50)
    ctx.setOnline({ boss, buyer, poor })
    local broke = buy(poor, "rk", 1)
    check(first.ok and again.ok and again.duplicate == true and again.txId == first.txId and again.mine == 2
        and conflict.ok == false and broke.error == "insufficient_funds" and broke.mine == 0
        and rowFor(buyer).mine == 2 and rowFor(buyer).remaining == p.totals[1] - 2
        and L.getBalance(S.principal(buyer), "survivor").available == 100000 - 20,
        "RK-9: a resent order, the same id for another order and an order without the money take nothing from the shelf or the player's limit")
end)()

;(function()
    -- the per-player limit: across restocks, currencies and logins of one wallet, back at the reset
    local both = { survivor = { price = 10, bidPrice = 5, buyback = false }, cat = { price = 10, bidPrice = 5, buyback = false } }
    local boss, buyer, other, day = stocked("rk-each", { perPlayerCap = 2, prices = both })
    legacyRoute("rk-each-alt", S.principal(buyer))
    local alt = fakePlayer("rk-each-alt"); alt.x, alt.y = 101, 200; alt.inventory = fakeInventory(50)
    ctx.setOnline({ boss, buyer, other, alt })
    local _, p = restockToday(boss, "rk", 20)
    ctx.setNow(day + p.minutes[1] * MIN)
    local tooMany = buy(buyer, "rk", 3)
    local from = #ctx.sent() + 1
    local one, two = buy(buyer, "rk", 1), buy(buyer, "rk", 1, "cat")
    local lists, twins = #heard("shop.list", from), heard("shop.stock", from, alt)
    local own, others = heard("shop.stock", from, buyer), heard("shop.stock", from, other)
    ctx.setNow(day + p.minutes[2] * MIN)
    local later, coins, twin = buy(buyer, "rk", 1), buy(buyer, "rk", 1, "cat"), buy(alt, "rk", 1)
    local free = buy(other, "rk", 2)
    ctx.setNow(day + DAY + 1000)
    local _, tomorrow = restockToday(boss, "rk", 20)
    ctx.setNow(day + DAY + tomorrow.minutes[1] * MIN)
    local fresh2 = buy(buyer, "rk", 2)
    check(tooMany.error == "player_cap" and one.ok and two.ok and two.mine == 2 and later.error == "player_cap" and coins.error == "player_cap"
        and S.principal(alt) == S.principal(buyer) and twin.error == "player_cap" and free.ok and fresh2.ok and fresh2.mine == 2,
        "RK-10: a player who bought the limit in the morning is refused at the next restock in either currency and through another login of the same wallet, while others buy; the next day it is open again")
    check(lists == 0 and #twins == 2 and #own == 2 and #others == 2 and twins[1].mine == 1 and twins[2].mine == 2 and own[2].mine == 2
        and others[1].mine == nil and others[2].mine == nil and twins[2].remaining == others[2].remaining
        and twins[2].shopSeq == others[2].shopSeq and twins[2].through == others[2].through and own[2].shopSeq == others[2].shopSeq,
        "RK-22: each purchase brings the new count to every login on that wallet with the shared row, and to nobody else")

    -- without a restock: beside a shared total, and on its own
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", restockSchedule = "", dailyCap = 3, revision = Shop.revision() }).ok)
    ctx.setNow(day + 2 * DAY + 1000)
    local a, b, c = buy(buyer, "rk", 2), buy(buyer, "rk", 1), buy(other, "rk", 2)
    local d = buy(other, "rk", 1)
    local shared = rowFor(other)
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", dailyCap = 0, revision = Shop.revision() }).ok)
    ctx.setNow(day + 3 * DAY + 1000)
    from = #ctx.sent() + 1
    local e, f = buy(buyer, "rk", 2), buy(buyer, "rk", 1)
    local alone = heard("shop.stock", from, alt)
    local open = rowFor(buyer)
    local sold = cmd(boss, "admin.report", { days = 1, currency = "survivor" }).shop.rows[1]
    check(sold.sku == "rk" and sold.cap == 2 and sold.scope == "player" and sold.capDays == 1 and a.ok and b.error == "player_cap" and c.error == "daily_cap" and d.ok and shared.remaining == 0 and shared.used == nil
        and shared.dailyCap == 3 and shared.mine == 1 and e.ok and f.error == "player_cap" and open.remaining == nil and open.mine == 2 and open.rs == nil
        and #alone == 1 and alone[1].mine == 2 and alone[1].remaining == nil,
        "RK-11: the per-player limit also holds beside a shared total that is all out at the reset, and alone when the total is unlimited, which the report counts as a per-player cap and the wallet's other login hears of")

    -- the row's own cap counted per wallet: nobody else's list moves
    local fine = {}
    for i, scope in ipairs({ "player", "lifetime" }) do
        assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", perPlayerCap = 0, dailyCap = 90, dailyCapScope = scope, revision = Shop.revision() }).ok)
        ctx.setNow(day + (3 + i) * DAY + 1000)
        from = #ctx.sent() + 1
        local before, public, bag = rowFor(buyer).remaining, Shop.pushedSeq, buyer.inventory
        if i == 2 then buyer.inventory = fakeInventory(0.01) end      -- one handed over, one left as a letter
        local args = { id = "rk", count = 2, currency = "survivor", revision = Shop.revision(), acceptMail = true, requestId = "rk28-" .. i }
        local g, again, over = cmd(buyer, "shop.buy", args), cmd(buyer, "shop.buy", args), buy(buyer, "rk", 91)
        buyer.inventory = bag
        local told = heard("shop.list", from, alt)
        local list, account = told[1] or {}, S.principal(buyer)
        fine[i] = g.ok and (g.mailed == true) == (i == 2) and again.duplicate == true and over.ok == false
            and #told == 1 and findRow(list, "rk").remaining == before - 2 and list.account == account
            and list.unclaimed == M.unclaimed(account)
            and list.through == public and list.shopSeq > public and Shop.pushedSeq == public
            and #heard("shop.list", from) == 1 and #heard("shop.stock", from) == 0
    end
    check(fine[1] == true and fine[2] == true,
        "RK-28: a limit counted per wallet, daily or for good, reaches the wallet's other login once, with the letters it has left, and nobody else")
end)()

;(function()
    -- nothing is stored per restock: whatever happens in between, today's sales plus the shelf are what the table let out
    local boss, buyer, _, day = stocked("rk-steady")
    local text, p = restockToday(boss, "rk", 20)
    ctx.setNow(day + p.minutes[1] * MIN)
    assert(buy(buyer, "rk", 2).ok)
    local wrong = {}
    local function is(label, want)
        local row = rowFor(buyer)
        if not row or row.remaining ~= want then wrong[#wrong + 1] = label .. "=" .. tostring(row and row.remaining) end
    end
    is("after the sale", p.totals[1] - 2)
    fire("OnServerStarted")
    is("restarted", p.totals[1] - 2)
    ctx.setNow(day + p.minutes[3] * MIN + 1)   -- the server was down over two restocks
    ctx.clearSent()
    fire("OnServerStarted")
    fire("OnTickEvenPaused")
    is("down over two restocks", p.totals[3] - 2)
    local quiet = #heard("shop.restocked", 1) == 0
    local same = restockToday(boss, "rk", 20)
    local function set(fields)
        fields.action, fields.id, fields.revision = "set", "rk", Shop.revision()
        return cmd(boss, "admin.catalog", fields).ok
    end
    assert(set({ dailyCap = 16 }))
    local _, p16 = restockToday(boss, "rk", 16)
    is("a smaller limit", math.max(0, openAt(p16, p.minutes[3]) - 2))
    assert(set({ restockSchedule = "" }))
    is("all at reset", 14)
    assert(set({ dailyCap = 20, restockSchedule = RULE }))
    is("the rule back", p.totals[3] - 2)
    assert(cmd(boss, "admin.catalog", { action = "remove", ids = { "rk" }, reason = "rk" }).ok)
    assert(cmd(boss, "admin.catalog", { action = "add", id = "rk", item = "Base.Twine", qty = 1, dailyCap = 20, dailyCapScope = "global",
        restockSchedule = RULE, prices = quote(10, 5, false), revision = Shop.revision() }).ok)
    is("removed and added again", p.totals[3] - 2)
    ctx.setNow(day + p.minutes[1] * MIN)
    is("the clock put back", p.totals[1] - 2)
    ctx.setNow(day + 1439 * MIN)
    is("the end of the day", 18)
    check(#wrong == 0 and quiet and same == text,
        "RK-12: a restart, a stop over two restocks, a changed limit or rule, a row removed and added again and a clock put back never put out a lot twice nor lose one, and a start announces nothing: " .. table.concat(wrong, ", "))
end)()

;(function()
    -- the notice
    local boss, buyer, other, day = stocked("rk-tell", { perPlayerCap = 2 })
    local _, p = restockToday(boss, "rk", 20)
    tickAt(day + p.minutes[1] * MIN - 1)
    fire("OnTickEvenPaused")
    local early = #heard("shop.restocked", 1)
    local from = tickAt(day + p.minutes[1] * MIN)
    local mine, slots = heard("shop.restocked", from, buyer), heard("shop.slots", from, buyer)
    local all = #heard("shop.restocked", from)
    local extra = {}
    for k in pairs(mine[1] or {}) do extra[#extra + 1] = k end
    from = tickAt(day + p.minutes[1] * MIN + 1000)
    local repeated = #heard("shop.restocked", from)
    assert(buy(buyer, "rk", 2).ok)
    from = tickAt(day + p.minutes[2] * MIN)
    local full, theirs = #heard("shop.restocked", from, buyer), #heard("shop.restocked", from, other)
    from = tickAt(day + p.minutes[2] * MIN - 5000)              -- the clock steps back over the restock and runs on
    tickAt(day + p.minutes[2] * MIN)
    local back = #heard("shop.restocked", from)
    check(early == 0 and #mine == 1 and all == 4 and #slots == 1 and #mine[1].ids == 1 and mine[1].ids[1] == "rk"
        and mine[1].account == S.principal(buyer) and mine[1].through == slots[1].shopSeq and #extra == 3
        and repeated == 0 and full == 0 and theirs == 1 and back == 0,
        "RK-13: a restock is told once to every player online, by product only and tied to the push that carries it; a player at the limit hears nothing, and a clock put back does not repeat it")
    -- off, off the shelf, and an edit in between
    assert(cmd(boss, "admin.option", { key = "ShopRestockNotice", value = false }).ok)
    from = tickAt(day + p.minutes[3] * MIN)
    local off, moved = #heard("shop.restocked", from), #heard("shop.slots", from, buyer)
    assert(cmd(boss, "admin.option", { key = "ShopRestockNotice", value = true }).ok)
    from = #ctx.sent() + 1
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", dailyCap = 21, revision = Shop.revision() }).ok)
    assert(cmd(boss, "admin.catalog", { action = "reload" }).ok)
    fire("OnTickEvenPaused")
    local edited = #heard("shop.restocked", from)
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", enabled = false, revision = Shop.revision() }).ok)
    ctx.setNow(day + DAY + 1000)
    fire("OnTickEvenPaused")
    local _, q = restockToday(boss, "rk", 21)
    from = tickAt(day + DAY + q.minutes[1] * MIN)
    local shelf = #heard("shop.restocked", from)
    check(off == 0 and moved == 1 and edited == 0 and shelf == 0,
        "RK-14: the host's switch silences the notice but not the restock; an edit, a reload and a row off the shelf tell nobody")
end)()

;(function()
    -- a restock in the very first minute of a day, and both directions of one product in one minute
    local boss, buyer, _, day = stocked("rk-minute", { dailyCap = 20, restockSchedule = "R:1:1:20:20:0:0:1", buybackCap = 5,
        buybackSchedule = "R:2:2:2:3:0:720:720", prices = quote(10, 5, true) })
    ctx.setNow(day + DAY - 1000)
    fire("OnTickEvenPaused")
    local from = tickAt(day + DAY)
    local midnight = heard("shop.restocked", from, buyer)
    local list = heard("shop.list", from, buyer)
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", restockSchedule = "R:2:2:10:10:0:720:720", revision = Shop.revision() }).ok)
    tickAt(day + DAY + 720 * MIN - 1)
    from = tickAt(day + DAY + 720 * MIN)
    local push = heard("shop.slots", from, buyer)
    local rows = push[1] and push[1].items or {}
    check(#midnight == 1 and #list == 1 and midnight[1].through <= list[1].shopSeq and findRow(list[1], "rk").remaining == 20
        and #push == 1 and #rows == 1 and rows[1].remaining == 20 and rows[1].rs == B.RANDOM_LAST
        and rows[1].buybackRemaining == 5 and rows[1].bs == B.RANDOM_LAST,
        "RK-15: a restock at the reset itself is told with the new day's list, and a minute that opens both directions of one product sends one row with both")

    -- the same minute reached because the reset was moved onto it: a new day's list, but no notice
    assert(cmd(boss, "admin.catalog", { action = "set", id = "rk", restockSchedule = "R:1:1:20:20:0:0:1", revision = Shop.revision() }).ok)
    tickAt(day + DAY + 780 * MIN - 1500)
    assert(cmd(boss, "admin.option", { key = "RewardDayResetHour", value = 13 }).ok)
    from = tickAt(day + DAY + 780 * MIN + 500)
    local moved, told = heard("shop.list", from, buyer), #heard("shop.restocked", from)
    from = tickAt(day + 2 * DAY + 780 * MIN)
    check(#moved == 1 and findRow(moved[1], "rk").remaining == 20 and told == 0 and #heard("shop.restocked", from, buyer) == 1,
        "RK-23: moving the reset hour onto a restock sends the new list without a notice, and the next day's restock is told again")
end)()

;(function()
    -- UTC-12 to UTC+12 keeps the instant a day starts and moves its date: the running server has to follow
    local boss, _, buyer = fresh("rk-zone")
    assert(cmd(boss, "admin.option", { key = "RewardTimezoneUTC", value = -12 }).ok)
    assert(cmd(boss, "admin.catalog", { action = "add", id = "rz", item = "Base.Twine", qty = 1, enabled = false,
        buybackCap = 100, buybackSchedule = "R:2:4:20:60:300:1200:60", prices = quote(10, 1, true), revision = Shop.revision() }).ok)
    local start = R.dayStartMs(ctx.now()) + DAY
    ctx.setNow(start + 1000)
    fire("OnTickEvenPaused")
    local old = today(boss, "rz", 100)
    assert(cmd(boss, "admin.option", { key = "RewardTimezoneUTC", value = 12 }).ok)
    fire("OnTickEvenPaused")
    local text, p = today(boss, "rz", 100)
    local same, wrong = R.dayStartMs(ctx.now()) == start, {}
    for i, m in ipairs(p.minutes) do
        tickAt(start + m * MIN - 1)
        fire("OnTickEvenPaused")
        local from = tickAt(start + m * MIN)
        local n, push = countPushes(buyer, from)
        local row = push and findRow(push, "rz")
        if n ~= 1 or not row or row.buybackRemaining ~= p.totals[i] then wrong[#wrong + 1] = m end
    end
    check(same and old ~= text and #wrong == 0,
        "RK-16: a time zone moved by a whole day pushes the new date's releases at their own minutes, not the old date's: " .. table.concat(wrong, ","))
end)()

-- The player's side, through the real client: when the notice is shown and what a card says.
;(function()
    local saved = { require = require, client = EC.Client, events = Events, isClient = isClient, send = sendClientCommand,
        getPlayer = getPlayer, getText = getText, getTextOrNull = getTextOrNull, options = EC.Options,
        v1client = EC.v1 and EC.v1.Client, ISButton = ISButton, ISPanel = ISPanel }
    local added, ticks = {}, {}
    Events = setmetatable({}, { __index = function(_, name)
        return { Add = function(fn) added[name] = fn; if name == "OnTick" then ticks[fn] = true end end,
            Remove = function(fn) if name == "OnTick" then ticks[fn] = nil end end }
    end })
    require = function(name)
        if name == "MinidoracatEconomy/ECReadGate" then dofile(ctx.media .. "/client/MinidoracatEconomy/ECReadGate.lua")
        elseif name == "MinidoracatEconomy/ECEntitlementClient" then EC.Client.Entitlements = { RENTAL_PERIODS_MAX = 12 } end
        return true
    end
    isClient = function() return true end
    getPlayer = function() return {} end
    getText = function(key, ...)
        local out = { (string.gsub(key, "^IGUI_MinidoracatEconomy_", "")) }
        for _, v in ipairs({ ... }) do out[#out + 1] = tostring(v) end
        return table.concat(out, "|")
    end
    getTextOrNull = function() return nil end
    local asked, readId = 0, nil
    sendClientCommand = function(_, _, command, args)
        if command == "shop.list" then asked, readId = asked + 1, args.requestId end
    end
    local want = true
    EC.Options = { restockNotice = function() return want end }
    EC.Client = nil
    dofile(ctx.media .. "/client/MinidoracatEconomy/ECClient.lua")
    local C = EC.Client
    local toasts = {}
    C.toast = function(text) toasts[#toasts + 1] = text end
    C.itemLabel = function(ft) return ft end
    C.moveableSprite = function() return nil end
    local host = true
    C.option = function(key) if key == "ShopRestockNotice" then return host end end
    local function server(command, args) added.OnServerCommand(EC.COMMAND_MODULE, command, args) end
    local function pump()
        local list = {}
        for fn in pairs(ticks) do list[#list + 1] = fn end
        for _, fn in ipairs(list) do fn() end
    end
    added.OnGameStart()
    pump()
    local coins = { { id = "survivor", enabled = true } }
    server("hello.ack", { login = "a", account = "a", unclaimed = 0, currencies = coins })
    local function sale(id, over)
        local it = { id = id, item = "Base." .. id, name = id, qty = 1, remaining = 5, rs = -1, dailyCapScope = "global", mine = 0,
            prices = { survivor = { price = 10, enabled = true } } }
        for k, v in pairs(over or {}) do it[k] = v end
        return it
    end
    local function shelf(seq, items, account)
        local prior = C.shop
        server("shop.list", { ok = true, account = account or "a", revision = "r", shopSeq = seq, through = seq, items = items, buyback = { byCurrency = {} },
            requestId = readId })
        assert(C.shop ~= prior, "the list is taken")
    end
    shelf(1, { sale("Axe", { remaining = 0 }), sale("Saw"), sale("Pen", { perPlayerCap = 2, mine = 2 }), sale("Off", { enabled = false }) })
    pump()
    local t0 = ctx.now()
    server("shop.restocked", { account = "a", ids = { "Axe" }, through = 2 })
    pump(); pump()
    local held = #toasts                                       -- the restock itself has not arrived yet
    C.shop.items[1].buybackRemaining, C.shop.items[1].bs = 7, -1
    server("shop.slots", { revision = "r", shopSeq = 2, through = 1, nowMinute = 1, items = { { id = "Axe", remaining = 4, rs = -1 } } })
    pump()
    local axe = C.shop.items[1]
    local sides = axe.remaining == 4 and axe.buybackRemaining == 7 and axe.bs == -1
    server("shop.slots", { revision = "r", shopSeq = 3, through = 2, nowMinute = 1, items = { { id = "Axe", buybackRemaining = 9, bs = -2 } } })
    sides = sides and axe.remaining == 4 and axe.rs == -1 and axe.buybackRemaining == 9 and axe.bs == -2
    local first = #toasts == 1 and toasts[1]
    ctx.setNow(t0 + 29 * MIN)
    server("shop.restocked", { account = "a", ids = { "Saw" }, through = 2 })
    server("shop.restocked", { account = "a", ids = { "Axe", "Pen", "Off", "gone" }, through = 2 })
    pump()
    local waited = #toasts == 1
    ctx.setNow(t0 + 30 * MIN)
    pump(); pump()
    check(held == 0 and sides and first == "Shop_RestockedOne|Axe" and waited and #toasts == 2 and toasts[2] == "Shop_RestockedTwo|Axe|Saw",
        "RK-17: the notice waits for the restock it speaks of, then at most one per 30 minutes names everything that came in, without what is off the shelf or already at the player's limit (" .. tostring(toasts[2]) .. ")")
    -- a push that never came: the notice behind it waits for the list this asks for
    local n = #toasts
    ctx.setNow(ctx.now() + 31 * MIN)
    pump()
    asked = 0
    server("shop.slots", { revision = "r", shopSeq = 5, through = 4, nowMinute = 1, items = { { id = "Saw", remaining = 9, rs = -1 } } })
    server("shop.restocked", { account = "a", ids = { "Saw" }, through = 5 })
    for _ = 1, 3 do pump(); advance(1000) end                  -- the read before it is still settling
    local gap = asked == 1 and C.shop.items[2].remaining == 5 and #toasts == n
    shelf(6, { sale("Axe", { remaining = 4 }), sale("Saw"), sale("Pen", { perPlayerCap = 2, mine = 2 }), sale("Off", { enabled = false }) })
    pump()
    check(gap and #toasts == n + 1 and toasts[#toasts] == "Shop_RestockedOne|Saw",
        "RK-24: a gap in the pushes asks for one new list, and the notice behind it waits for that list")
    -- a list only this wallet gets, overtaken by a sale: the notice waits for the list it asks for
    n = #toasts
    ctx.setNow(ctx.now() + 31 * MIN)
    local open = sale("Pen", { perPlayerCap = 1 })
    shelf(7, { sale("Saw"), open })
    pump()
    asked = 0
    server("shop.restocked", { account = "a", ids = { "Pen" }, through = 9 })
    server("shop.stock", { revision = "r", shopSeq = 9, through = 7, id = "Pen", remaining = 4 })
    server("shop.list", { ok = true, account = "a", revision = "r", shopSeq = 8, through = 7, items = { sale("Saw"), sale("Pen", { perPlayerCap = 1, mine = 1 }) },
        buyback = { byCurrency = {} } })
    for _ = 1, 3 do pump(); advance(1000) end
    local kept = asked == 1 and C.shop.items[2] == open and #toasts == n
    shelf(10, { sale("Axe", { remaining = 4 }), sale("Saw"), sale("Pen", { perPlayerCap = 1, mine = 1 }) })
    pump()
    local quiet = #toasts == n
    -- an answer that never comes holds it for one timeout, not forever
    advance(1000)
    C.requestShop()
    server("shop.restocked", { account = "a", ids = { "Saw" }, through = 10 })
    pump()
    local held2 = asked == 2 and #toasts == n
    advance(9000)
    pump()
    check(kept and quiet and held2 and #toasts == n + 1 and toasts[#toasts] == "Shop_RestockedOne|Saw",
        "RK-27: a wallet's own list lost on the way is read again before the notice shows, and a read that never answers holds it only until it times out")
    -- the wallet's own count comes with the sale itself, whichever login bought: no list is needed for it
    n = #toasts
    ctx.setNow(ctx.now() + 31 * MIN)
    shelf(11, { sale("Axe", { remaining = 4 }), sale("Saw"), sale("Pen", { perPlayerCap = 2 }) })
    pump()
    asked = 0
    server("shop.restocked", { account = "a", ids = { "Pen" }, through = 13 })
    server("shop.stock", { revision = "r", shopSeq = 12, through = 11, id = "Pen", remaining = 4, mine = 2 })
    server("shop.stock", { revision = "r", shopSeq = 13, through = 12, id = "Pen", remaining = 3 })      -- somebody else
    pump()
    local pen = C.shop.items[3]
    local full = #toasts == n and pen.mine == 2 and pen.remaining == 3
    server("shop.restocked", { account = "a", ids = { "Pen" }, through = 14 })
    pen.mine = 1
    server("shop.stock", { revision = "r", shopSeq = 14, through = 13, id = "Pen", remaining = 2 })
    pump()
    check(full and asked == 0 and #toasts == n + 1 and toasts[#toasts] == "Shop_RestockedOne|Pen",
        "RK-28: a purchase by another login of this wallet brings this player's own count along, and what they bought up is not announced")
    -- what changed while the notice waited for its half hour
    n = #toasts
    server("shop.restocked", { account = "a", ids = { "Axe", "Saw" }, through = 10 })
    pump()
    server("config", { currencies = { { id = "survivor", enabled = false } } })
    ctx.setNow(ctx.now() + 31 * MIN)
    pump()
    local closed = #toasts == n
    server("config", { currencies = coins })
    server("shop.restocked", { account = "a", ids = { "Axe", "Saw" }, through = 10 })
    local once = sale("Axe")
    once.rs = nil
    shelf(21, { once, sale("Saw"), sale("Pen", { perPlayerCap = 2, mine = 2 }) })
    pump()
    check(closed and #toasts == n + 1 and toasts[#toasts] == "Shop_RestockedOne|Saw",
        "RK-25: a currency closed or a restock taken off while the notice waited keeps the product out of it")
    -- the switches, another wallet and nothing left to buy
    n = #toasts
    local function tell(ids)
        ctx.setNow(ctx.now() + 31 * MIN)
        server("shop.restocked", { account = "a", ids = ids, through = 11 })
        pump()
        return #toasts - n
    end
    want = false
    local mineOff = tell({ "Saw" })
    want, host = true, false
    local hostOff = tell({ "Saw" })
    host = true
    server("shop.restocked", { account = "b", ids = { "Saw" }, through = 2 })
    pump()
    local foreign = #toasts - n
    local pumps = EC.countKeys(ticks)
    local nothing = tell({ "Pen" })
    local idle = EC.countKeys(ticks) <= pumps
    local many = tell({ "Axe", "Saw" }) == 1
    n = #toasts
    ctx.setNow(ctx.now() + 5 * MIN)
    server("shop.restocked", { account = "a", ids = { "Saw" }, through = 2 })
    server("identity.unverified", { seq = 100 })
    server("hello.ack", { login = "b", account = "b", unclaimed = 0, currencies = coins })
    shelf(12, { sale("Saw") }, "b")
    ctx.setNow(ctx.now() + 31 * MIN)
    pump()
    check(mineOff == 0 and hostOff == 0 and foreign == 0 and nothing == 0 and idle and many
        and #toasts == n + 1 and toasts[#toasts] == "Identity_Unverified",
        "RK-18: the player's switch, the host's switch, another wallet's notice and a product nobody here can still buy show nothing, and a wallet left behind takes its waiting notice with it")
    server("shop.restocked", { account = "b", ids = { "Saw" }, through = 12 })
    pump()
    server("identity.unverified", { seq = 101 })
    server("hello.ack", { login = "c", account = "c", unclaimed = 0, currencies = coins })
    shelf(13, { sale("Saw") }, "c")
    n = #toasts
    server("shop.restocked", { account = "c", ids = { "Saw" }, through = 13 })
    pump()
    local next1, shownAt = #toasts == n + 1, ctx.now()
    server("shop.restocked", { account = "c", ids = { "Saw" }, through = 13 })
    ctx.setNow(shownAt - 60 * MIN)
    pump()
    ctx.setNow(shownAt + 29 * MIN)
    pump()
    local early = #toasts == n + 1
    ctx.setNow(shownAt + 30 * MIN)
    pump()
    check(next1 and early and #toasts == n + 2,
        "RK-26: the half hour belongs to one wallet, and a clock that slipped back and was put right does not shorten it")

    -- the four states of a card, from the row the page builds
    ISButton, ISPanel = { derive = function(self) return setmetatable({}, { __index = self }) end }, { derive = function(self) return setmetatable({}, { __index = self }) end }
    dofile(ctx.media .. "/client/MinidoracatEconomy/ECWidgets.lua")
    dofile(ctx.media .. "/client/MinidoracatEconomy/ECPanelWidgets.lua")
    local W = C.PanelWidgets
    local bb = { enabled = false, byCurrency = {} }
    local function row(over) return W.shopRow(sale("Axe", over), "survivor", bb, { items = {} }) end
    local open = row({ remaining = 3, perPlayerCap = 2, mine = 1 })
    local waiting = row({ remaining = 0, perPlayerCap = 2, mine = 1 })
    local fullUp = row({ remaining = 0, rs = -2, perPlayerCap = 2, mine = 2 })
    local gone = row({ remaining = 0, rs = -2 })
    local fullMore = row({ remaining = 0, perPlayerCap = 2, mine = 2 })
    check(open.buyLabel == "Shop_Buy" and open.soldOut == false and open.buyMax == 1 and open.left == 3 and open.own == 1 and open.usedText == "1"
            and open.restockText == "Shop_RestockMore" and open.remainFull == "Card_Lots|3"
        and waiting.buyLabel == "Shop_WaitButton" and waiting.shut == "restock_wait" and waiting.remainFull == "Shop_ShelfEmpty"
        and fullUp.buyLabel == "Shop_FullButton" and fullUp.shut == "player_cap"
        and fullMore.buyLabel == "Shop_FullButton" and fullMore.remainFull == "Shop_ShelfEmpty" and fullMore.waiting and not fullUp.waiting
        and gone.buyLabel == "Shop_DoneButton" and gone.shut == "daily_cap" and gone.restockText == "Shop_RestockLast"
            and gone.remainFull == "Shop_DoneButton" and gone.each == nil,
        "RK-19: a restocked row reads buy, waiting for a restock, bought your limit or sold out today, and what may be bought is the smaller of the shelf and the player's own room")
    -- an item without `rs` keeps the words it always had
    local function plain(over)
        local it = sale("Axe", over)
        it.rs, it.mine = nil, over.mine
        return W.shopRow(it, "survivor", bb, { items = {} })
    end
    local old, unsaid = plain({ remaining = 0, dailyCap = 5, used = 5, mine = 2 }), plain({ remaining = 0, dailyCap = 5, used = 5 })
    local forever = plain({ remaining = 0, dailyCap = 5, used = 5, dailyCapScope = "lifetime" })
    local soloItem = sale("Axe", { dailyCap = 0, perPlayerCap = 3, mine = 1 })
    soloItem.rs, soloItem.remaining = nil, nil
    local solo = W.shopRow(soloItem, "survivor", bb, { items = {} })
    soloItem.mine = 3
    local soloFull = W.shopRow(soloItem, "survivor", bb, { items = {} })
    check(soloFull.shut == "player_cap" and soloFull.buyLabel == "Shop_FullButton" and soloFull.buyMax == 0
        and old.buyLabel == "Shop_SoldOutButton" and old.remainFull == "Shop_SoldOut" and old.restockText == nil and old.usedText == "2"
        and unsaid.usedText == nil and forever.usedText == "5" and forever.shut == "lifetime_cap" and forever.remainFull == "Shop_SoldOutLifetime"
        and solo.dailyCapScope == "player" and solo.dailyCap == 3 and solo.buyMax == 2 and solo.remainFull == "2 / 3" and solo.each == nil,
        "RK-20: a plain limited row keeps its words, counts what this player bought and never what the server sold, and a per-player limit without a shared total reads as a per-player daily limit")

    require, EC.Client, Events, isClient = saved.require, saved.client, saved.events, saved.isClient
    sendClientCommand, getPlayer, getText, getTextOrNull, EC.Options = saved.send, saved.getPlayer, saved.getText, saved.getTextOrNull, saved.options
    ISButton, ISPanel = saved.ISButton, saved.ISPanel
    if EC.v1 then EC.v1.Client = saved.v1client end
end)()

-- Restore shared harness globals so following scenarios start clean
SV.RewardDayResetHour, SV.RewardTimezoneUTC = savedHour, savedZone
SV.ShopBuybackEnabled = savedBbOn
SV.ShopBuybackPerAccountDaily, SV.ShopBuybackServerDaily = savedBbAcct, savedBbSrv
SV.BalanceMax = savedBalMax
knownItems["Base.Egg"] = savedEgg
ctx.setOnline({})
ctx.clearSent()
ctx.clearFiles()
