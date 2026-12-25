-- MinidoracatEconomyFor42 -- admin shop buyback schedule editor overlay (client). Adds one
-- namespace: C.AdminShopSchedule.
--
-- Pure calculation and formatting helpers live on C.AdminShopSchedule so ECAdminShop (summary,
-- validation, detail text) and offline tests read the same rules. The overlay itself
-- (C.AdminShopSchedule.create(page)) edits one SKU's per-batch schedule or a batch selection's
-- shared release times inside the shop page. Only the header and action bar stay pinned.
-- The sale side is the same window opened with `restock`: the random draw deals the daily purchase
-- limit out onto the shelf, so it has its own words (RESTOCK_WORDS) and no fixed times.
--
-- Nothing here sends a command: ECAdminShop owns the catalog snapshot, async action="schedule"
-- reads and Apply/Cancel persistence. Every displayed clock time is shifted by the server's
-- reward-day resetMinute; stored schedule strings remain reward-day offsets (0..1439).

require "ISUI/ISPanel"
require "ISUI/ISScrollBar"
require "ISUI/ISComboBox"
require "MinidoracatEconomy/ECWidgets"

require "MinidoracatEconomy/ECBuybackSchedule"

local EC = MinidoracatEconomy
local C = EC.Client
local U = C.UI

local S = {}
C.AdminShopSchedule = S

S.DAY = 1440
S.CAP_MAX = 1000000
S.PAGE_SIZE = 8

local DAY = S.DAY
local CAP_MAX = S.CAP_MAX
local PAGE_SIZE = S.PAGE_SIZE

local PAD = U.PAD or 12
local T = U.T or "IGUI_MinidoracatEconomy_"
local CARD_TITLE_H = U.CARD_TITLE_H or 36
local fontH = U.fontH or { small = 16, medium = 20 }
local text, textRight = U.text, U.textRight
local fitText, textWidth = U.fitText, U.textWidth
local amountText = U.amountText
local Button = U.Button
local entryText, setEntryText, setEntryEditable = U.entryText, U.setEntryText, U.setEntryEditable

local function tr(key) return getText(T .. key) end

-- What the restock side says instead; a key that is not here reads right for both.
local RESTOCK_WORDS = {
    Admin_Shop_Sched = "Admin_Shop_Restock", Admin_Shop_SchedTitleBatch = "Admin_Shop_RestockTitleBatch",
    Admin_Shop_BuybackCap = "Admin_Shop_Cap", Admin_Shop_SchedCapUnit = "Admin_Shop_RestockUnit",
    Admin_Shop_SchedAllDay = "Admin_Shop_RestockOnce", Admin_Shop_SchedClear = "Admin_Shop_RestockClear",
    Admin_Shop_SchedKeep = "Admin_Shop_RestockKeep", Admin_Shop_SchedErrCap = "Admin_Shop_RestockErrCap",
    Admin_Shop_SchedErrCapZero = "Admin_Shop_RestockErrCapZero",
    Admin_Shop_SchedBatchKeepNote = "Admin_Shop_RestockKeepNote",
    Admin_Shop_SchedBatchClearNote = "Admin_Shop_RestockClearNote",
    Admin_Shop_RandNote = "Admin_Shop_RestockNote", Admin_Shop_RandWindow = "Admin_Shop_RestockWindow",
    Admin_Shop_RandCapRange = "Admin_Shop_RestockCapRange",
    Admin_Shop_RandTodayTitle = "Admin_Shop_RestockTodayTitle",
    Admin_Shop_RandTodayUsed = "Admin_Shop_RestockTodayUsed",
    Admin_Shop_RandTodayMissing = "Admin_Shop_RestockTodayMissing",
    Admin_Shop_SchedColTime = "Admin_Shop_RestockColTime", Admin_Shop_SchedColCum = "Admin_Shop_RestockColCum",
    Admin_Shop_RandOpen = "Admin_Shop_RestockDone", Admin_Shop_RandWaiting = "Admin_Shop_RestockWaiting",
    Admin_Shop_SchedLoadFail = "Admin_Shop_RestockLoadFail", Admin_Shop_SchedLeave = "Admin_Shop_RestockLeave",
}
local function say(restock, key) return restock and RESTOCK_WORDS[key] or key end
local function lineH() return fontH.small + 6 end
local function chipH() return math.max(24, fontH.small + 6) end
local function entryH() return math.max(26, fontH.small + 12) end
local function tw(s) return textWidth(s, nil) end
local function fit(s, maxW, font) return fitText(s, maxW, font) end

local api = EC.BuybackSchedule

local function trimText(s)
    return string.match(tostring(s or ""), "^%s*(.-)%s*$") or ""
end

local function parseWhole(s)
    local digits = string.match(tostring(s or ""), "^%s*(%d+)%s*$")
    if not digits then return nil end
    if #digits > 9 then return nil end
    return tonumber(digits)
end

local function validInt(s, min, max)
    local n = parseWhole(s)
    if n == nil or n < min or n > max then return nil end
    return n
end

local function shiftDown()
    if Keyboard == nil or Keyboard.isKeyDown == nil then return false end
    local left, right = Keyboard.KEY_LSHIFT, Keyboard.KEY_RSHIFT
    if left == nil then return false end
    local ok, down = pcall(function()
        return Keyboard.isKeyDown(left) or (right ~= nil and Keyboard.isKeyDown(right))
    end)
    return ok and down == true
end

local function closeCombo(combo)
    if combo == nil or combo.expanded ~= true then return end
    combo.expanded = false
    if combo.popup ~= nil and combo.popup.parentCombo == combo and combo.hidePopup ~= nil then
        pcall(combo.hidePopup, combo)
    end
end

local function newCombo(owner, onChange)
    local c = ISComboBox:new(0, 0, 140, entryH(), owner, onChange)
    c:initialise()
    c:instantiate()
    c.doRepaintStencil = true
    c.backgroundColor = U.color("well")
    c.borderColor = U.color("border")
    c.textColor = U.color("text")
    c.backgroundColorMouseOver = U.color("hover")
    return c
end

local function releaseSlider(slider)
    if slider == nil then return end
    if slider._drag then
        slider._drag = nil
        if slider.setCapture then pcall(slider.setCapture, slider, false) end
    end
end

-- ---------- pure time / schedule helpers ----------

-- Server reward-day reset minute (0..1380), falling back to RewardDayResetHour option or 0.
function S.resetMinute(snap)
    local v = type(snap) == "table" and tonumber(snap.resetMinute) or nil
    if v == nil then
        local opt = C.options and C.options.RewardDayResetHour
        local h = type(opt) == "table" and tonumber(opt.value) or nil
        if h ~= nil then v = math.floor(h) * 60 end
    end
    if v == nil then return 0 end
    v = math.floor(v)
    if v < 0 then return 0 end
    if v > 1380 then return 1380 end
    return v
end

-- Server reward-day timezone offset in minutes, falling back to RewardTimezoneUTC or client offset.
function S.zoneMinutes(snap, fallbackOffset)
    local v = type(snap) == "table" and tonumber(snap.zoneMinutes) or nil
    if v == nil then
        local opt = C.options and C.options.RewardTimezoneUTC
        local tz = type(opt) == "table" and tonumber(opt.value) or nil
        if tz ~= nil then v = math.floor(tz * 60 + 0.5) end
    end
    if v == nil then v = tonumber(fallbackOffset) or 0 end
    return math.floor(v)
end

-- Current reward-day offset (0..1439) for preview initialization.
function S.nowOffset(snap, resetMin, zoneMin)
    local nowMin = type(snap) == "table" and tonumber(snap.nowMinute) or nil
    if nowMin == nil then
        local totalMin = math.floor((EC.now() + (tonumber(zoneMin) or 0) * 60000) / 60000)
        nowMin = totalMin - math.floor(totalMin / DAY) * DAY
    else
        nowMin = math.floor(nowMin)
        nowMin = nowMin - math.floor(nowMin / DAY) * DAY
    end
    local off = nowMin - (tonumber(resetMin) or 0)
    if off < 0 then off = off + DAY end
    return off
end

function S.tzLabel(zoneMin)
    local z = math.floor(tonumber(zoneMin) or 0)
    local absZ = math.abs(z)
    local whole = math.floor(absZ / 60)
    local mins = absZ - whole * 60
    local sign = z < 0 and "-" or "+"
    local body = sign .. tostring(whole)
    if mins > 0 then
        body = body .. ":" .. (mins < 10 and ("0" .. tostring(mins)) or tostring(mins))
    end
    return getText(T .. "Admin_Set_Timezone", body)
end

function S.clockForOffset(resetMin, offset)
    local absMin = (tonumber(resetMin) or 0) + (tonumber(offset) or 0)
    local nextDay = absMin >= DAY
    local clock = api.time(absMin)
    return clock, nextDay
end

function S.clockLabel(resetMin, offset)
    local clock, nextDay = S.clockForOffset(resetMin, offset)
    if nextDay then return getText(T .. "Admin_Shop_SchedNextDay", clock) end
    return clock
end

function S.offsetFromText(raw, resetMin)
    local clockMin = api.parseTime(trimText(raw))
    if clockMin == nil then return nil end
    local off = clockMin - (tonumber(resetMin) or 0)
    if off < 0 then off = off + DAY end
    return off
end

function S.sumScheduleText(str)
    if type(str) ~= "string" or str == "" then return 0 end
    local total = 0
    for qty in string.gmatch(str, ":(%d+)") do
        total = total + (tonumber(qty) or 0)
    end
    return total
end

function S.parseSchedule(str, resetMin)
    if str == nil or str == "" then return {} end
    if type(str) ~= "string" then return nil end
    local cap = S.sumScheduleText(str)
    if cap <= 0 then return nil end
    local parsed = api.parse(str, cap)
    if type(parsed) ~= "table" or type(parsed.minutes) ~= "table" or type(parsed.totals) ~= "table" then
        return nil
    end
    local slots, prevTotal = {}, 0
    for i = 1, #parsed.minutes do
        local off = parsed.minutes[i]
        local tot = parsed.totals[i]
        local qty = tot - prevTotal
        prevTotal = tot
        local clock = S.clockForOffset(resetMin, off)
        slots[i] = { time = clock, qty = tostring(qty) }
    end
    return slots
end

function S.parseTimes(str, resetMin)
    if str == nil or str == "" then return {} end
    if type(str) ~= "string" then return nil end
    local slots, prev = {}, -1
    for part in string.gmatch(str, "[^,]+") do
        local m = validInt(part, 0, DAY - 1)
        if m == nil or m <= prev then return nil end
        prev = m
        local clock = S.clockForOffset(resetMin, m)
        slots[#slots + 1] = { time = clock }
    end
    if #slots == 0 then return nil end
    return slots
end

function S.splitSlots(cap, count, resetMin, withQty)
    local slots = {}
    local n = math.max(1, math.min(DAY, math.floor(tonumber(count) or 1)))
    local c = math.max(0, math.floor(tonumber(cap) or 0))
    for i = 1, n do
        local off = math.floor(DAY * (i - 1) / n)
        local clock = S.clockForOffset(resetMin, off)
        if withQty then
            local q = api.share(c, n, i)
            slots[i] = { time = clock, qty = tostring(q) }
        else
            slots[i] = { time = clock }
        end
    end
    return slots
end

function S.scheduleBrief(str, resetMin, maxShown)
    local slots = S.parseSchedule(str, resetMin)
    if slots == nil or #slots == 0 then return 0, nil end
    local limit = math.min(#slots, maxShown or 4)
    local sep = tr("Admin_Set_ListSep")
    local parts = {}
    for i = 1, limit do
        local off = S.offsetFromText(slots[i].time, resetMin)
        local label = off ~= nil and S.clockLabel(resetMin, off) or slots[i].time
        parts[i] = getText(T .. "Admin_Shop_SchedSlotBrief", label, slots[i].qty)
    end
    local out = table.concat(parts, sep)
    if #slots > limit then
        out = out .. sep .. getText(T .. "Admin_Shop_SchedMore", tostring(#slots - limit))
    end
    return #slots, out
end

function S.timesBrief(str, resetMin, maxShown)
    local slots = S.parseTimes(str, resetMin)
    if slots == nil or #slots == 0 then return 0, nil end
    local limit = math.min(#slots, maxShown or 5)
    local sep = tr("Admin_Set_ListSep")
    local parts = {}
    for i = 1, limit do
        local off = S.offsetFromText(slots[i].time, resetMin)
        parts[i] = off ~= nil and S.clockLabel(resetMin, off) or slots[i].time
    end
    local out = table.concat(parts, sep)
    if #slots > limit then
        out = out .. sep .. getText(T .. "Admin_Shop_SchedMore", tostring(#slots - limit))
    end
    return #slots, out
end

function S.bsBrief(bs)
    local count, clockText, qty, tomorrow = api.next(bs)
    local n = tonumber(count)
    local nextText = nil
    if type(clockText) == "string" and clockText ~= "" and tonumber(qty) ~= nil then
        local when = tomorrow == true and getText(T .. "Admin_Shop_SchedNextDay", clockText) or clockText
        nextText = getText(T .. "Admin_Shop_SchedSimNext", when, tostring(math.floor(qty)))
    end
    return n, nextText
end

-- ---------- daily random rule ("R:minB:maxB:minQ:maxQ:start:end:gap", reward-day offsets) ----------

S.RANDOM_EXAMPLE = { minB = 3, maxB = 5, minQ = 5, maxQ = 15, start = 0, finish = DAY - 1, gap = 120 }
S.RANDOM_KEYS = { "minB", "maxB", "minQ", "maxQ", "start", "finish", "gap" }

function S.isRandomText(str)
    return type(str) == "string" and string.sub(str, 1, 2) == "R:"
end

-- Editor texts for a stored rule; anything that is not one opens on the example.
function S.randomState(str, resetMin)
    local r = S.isRandomText(str) and api.random(str) or nil
    r = r or S.RANDOM_EXAMPLE
    return {
        minB = tostring(r.minB), maxB = tostring(r.maxB), minQ = tostring(r.minQ), maxQ = tostring(r.maxQ),
        start = (S.clockForOffset(resetMin, r.start)), finish = (S.clockForOffset(resetMin, r.finish)),
        gap = tostring(r.gap),
    }
end

function S.randomBrief(str, resetMin)
    local r = S.isRandomText(str) and api.random(str) or nil
    if r == nil then return nil end
    return getText(T .. "Admin_Shop_RandBrief", tostring(r.minB), tostring(r.maxB), amountText(r.minQ),
        amountText(r.maxQ), S.clockLabel(resetMin, r.start), S.clockLabel(resetMin, r.finish), tostring(r.gap))
end

-- Field-level check of the rule alone (no cap). values are numbers or nil; lo..hi is the cap range
-- a valid rule can fill, text the encoded rule once everything but the cap is right.
function S.evaluateRandom(rand, resetMin)
    local r = type(rand) == "table" and rand or {}
    local rmax = api.RANDOM_MAX
    local v, err = {}, {}
    v.minB, v.maxB = validInt(r.minB, 1, rmax), validInt(r.maxB, 1, rmax)
    v.minQ, v.maxQ = validInt(r.minQ, 1, CAP_MAX), validInt(r.maxQ, 1, CAP_MAX)
    v.start, v.finish = S.offsetFromText(r.start, resetMin), S.offsetFromText(r.finish, resetMin)
    v.gap = validInt(r.gap, 1, DAY - 1)
    local bErr = getText(T .. "Admin_Shop_RandErrBatches", tostring(rmax))
    local qErr = getText(T .. "Admin_Shop_RandErrQty", amountText(CAP_MAX))
    if v.minB == nil then err.minB = bErr end
    if v.maxB == nil or (v.minB ~= nil and v.maxB < v.minB) then err.maxB = bErr end
    if v.minQ == nil then err.minQ = qErr end
    if v.maxQ == nil or (v.minQ ~= nil and v.maxQ < v.minQ) then err.maxQ = qErr end
    if v.start == nil then err.start = tr("Admin_Shop_RandErrTime") end
    if v.finish == nil then
        err.finish = tr("Admin_Shop_RandErrTime")
    elseif v.start ~= nil and v.finish < v.start then
        err.finish = tr("Admin_Shop_RandErrWindow")
    end
    if v.gap == nil then err.gap = tr("Admin_Shop_RandErrGap") end
    local out = { values = v, fieldErr = err }
    for _, key in ipairs(S.RANDOM_KEYS) do
        if err[key] ~= nil then
            out.problem = err[key]
            return out
        end
    end
    local span, need = v.finish - v.start, (v.maxB - 1) * v.gap
    if need > span then
        err.gap = getText(T .. "Admin_Shop_RandErrSpan", tostring(v.maxB), tostring(v.gap), tostring(need), tostring(span))
        out.problem = err.gap
        return out
    end
    local text = "R:" .. v.minB .. ":" .. v.maxB .. ":" .. v.minQ .. ":" .. v.maxQ .. ":"
        .. v.start .. ":" .. v.finish .. ":" .. v.gap
    local rule = api.random(text)
    if not rule then
        out.problem = tr("Admin_Shop_RandErrRange")
        err.maxB, err.minQ = out.problem, out.problem
        return out
    end
    out.lo, out.hi, out.text = rule.minCap, rule.maxCap, text
    return out
end

function S.randomCapError(rv, cap)
    if cap < rv.lo or cap > rv.hi then
        return getText(T .. "Admin_Shop_RandErrCap", amountText(cap), amountText(rv.lo), amountText(rv.hi))
    end
end

-- The server's real table for the stored rule on its reward day `day` (YYYYMMDD); never a
-- simulation. nil when the stored schedule is not random; { missing = true } when it is but the
-- day's table did not arrive, so it can never read as "all day".
function S.todayTable(stored, today, day, used, nowOff)
    if not S.isRandomText(stored) then return nil end
    local dayText = type(day) == "number" and string.format("%d", day) or tostring(day or "")
    local y, mo, d = string.match(dayText, "^(%d%d%d%d)(%d%d)(%d%d)$")
    local total = type(today) == "string" and S.sumScheduleText(today) or 0
    local parsed = y ~= nil and total > 0 and api.parse(today, total) or nil
    if parsed == nil then return { missing = true } end
    local at = math.floor(tonumber(nowOff) or 0)
    local out = { day = y .. "-" .. mo .. "-" .. d, rows = {}, total = total, opened = 0,
        used = math.max(0, math.floor(tonumber(used) or 0)), nowOffset = at }
    local prev = 0
    for i, off in ipairs(parsed.minutes) do
        local cum = parsed.totals[i]
        local open = off <= at
        if open then out.opened = cum end
        out.rows[i] = { offset = off, qty = cum - prev, cum = cum, open = open }
        prev = cum
    end
    out.remaining = math.max(0, out.opened - out.used)
    return out
end

-- ---------- pure evaluation (single & batch) ----------

local function singleSimText(ev, resetMin, state)
    if ev.problem ~= nil then
        ev.simMain = tr("Admin_Shop_SchedSimFix")
        ev.simSub = ""
        ev.simToken = "textFaint"
        return
    end
    if not ev.usedOk then
        ev.simMain = getText(T .. "Admin_Shop_SchedErrUsed", amountText(CAP_MAX))
        ev.simSub = ""
        ev.simToken = "errorText"
        return
    end
    if ev.cap <= 0 then
        ev.simMain = tr("Admin_Shop_SchedNoCapNote")
        ev.simSub = ""
        ev.simToken = "textMuted"
        return
    end
    local remain = math.max(0, ev.opened - ev.used)
    ev.remaining = remain
    ev.simMain = getText(T .. "Admin_Shop_SchedSimLeft", amountText(ev.opened), amountText(remain))
    ev.simToken = remain > 0 and "accent" or "warn"
    local up = ev.upcoming
    if up ~= nil then
        local when = S.clockLabel(resetMin, up.off)
        if ev.opened < ev.used then
            ev.simSub = getText(T .. "Admin_Shop_SchedSimCatchup", when, amountText(up.sum))
        else
            ev.simSub = getText(T .. "Admin_Shop_SchedSimNext", when, amountText(up.qty))
        end
    elseif ev.used >= ev.cap then
        local firstOff = (state.multi and ev.rowOffset[1]) or 0
        local firstWhen = S.clockForOffset(resetMin, firstOff)
        ev.simSub = getText(T .. "Admin_Shop_SchedSimFull", firstWhen)
    else
        ev.simSub = tr("Admin_Shop_SchedSimDone")
    end
end

local function randomSingle(ev, state, resetMin)
    local rv = S.evaluateRandom(state.rand, resetMin)
    ev.rand = rv
    if ev.problem == nil then
        if ev.cap <= 0 then
            ev.problem = tr(say(state.restock, "Admin_Shop_SchedErrCapZero"))
        elseif rv.problem ~= nil then
            ev.problem = rv.problem
        else
            ev.capErr = S.randomCapError(rv, ev.cap)
            ev.problem = ev.capErr
        end
    end
    ev.canApply = ev.problem == nil
    if ev.canApply then ev.encoded = rv.text end
    return ev
end

function S.evaluateSingle(state, resetMin)
    local cap = validInt(state.capText, 0, CAP_MAX)
    local capOk = cap ~= nil
    local used = validInt(state.usedText, 0, CAP_MAX)
    local usedOk = used ~= nil
    local at = math.max(0, math.min(DAY - 1, math.floor(tonumber(state.atOffset) or 0)))
    local ev = {
        capOk = capOk, cap = cap or 0, usedOk = usedOk, used = used or 0,
        at = at, problem = nil, badRow = 0, badTime = false,
        countErr = nil, countPending = false, countNum = nil,
        sum = 0, opened = 0, remaining = 0, upcoming = nil,
        rowTimeErr = {}, rowQtyErr = {}, rowCum = {}, rowNextDay = {}, rowOffset = {},
        canSplit = false, canEqual = false, canAdd = false, canApply = false,
        encoded = nil, simMain = "", simSub = "", simToken = "textFaint",
    }
    if not capOk then
        ev.problem = getText(T .. say(state.restock, "Admin_Shop_SchedErrCap"), amountText(CAP_MAX))
    elseif state.multi and cap == 0 then
        ev.problem = tr("Admin_Shop_SchedErrCapZero")
    end
    if state.random then return randomSingle(ev, state, resetMin) end
    if not state.multi then
        ev.opened = ev.cap
        ev.encoded = ev.problem == nil and "" or nil
        ev.canApply = ev.problem == nil
        singleSimText(ev, resetMin, state)
        return ev
    end
    local slots = state.slots
    local len = #slots
    local maxCount = capOk and math.min(DAY, math.max(0, cap)) or DAY
    local cn = validInt(state.countText, 1, DAY)
    if cn == nil or (capOk and cn > cap) then
        ev.countErr = getText(T .. "Admin_Shop_SchedErrCount", amountText(math.max(1, maxCount)))
    end
    ev.countNum = cn
    ev.countPending = ev.countErr ~= nil or cn ~= len
    ev.canSplit = capOk and cap > 0 and ev.countErr == nil
    ev.canEqual = capOk and cap >= len and len > 0 and not ev.countPending
    if ev.countPending and ev.problem == nil then
        ev.problem = ev.countErr or getText(T .. "Admin_Shop_SchedSplitPending", tostring(len))
    end
    local prevOff, sum, sumBad = -1, 0, false
    local encodedParts = {}
    for i = 1, len do
        local row = slots[i]
        local off = S.offsetFromText(row.time, resetMin)
        local tErr = nil
        if off == nil then
            tErr = getText(T .. "Admin_Shop_SchedErrTime", tostring(i))
        elseif off <= prevOff then
            tErr = getText(T .. "Admin_Shop_SchedErrOrder", tostring(i))
        end
        if off ~= nil then
            prevOff = math.max(prevOff, off)
            ev.rowOffset[i] = off
            ev.rowNextDay[i] = (resetMin + off) >= DAY
        end
        local q = validInt(row.qty, 1, CAP_MAX)
        local qErr = q == nil and getText(T .. "Admin_Shop_SchedErrQty", tostring(i)) or nil
        ev.rowTimeErr[i] = tErr
        ev.rowQtyErr[i] = qErr
        if tErr ~= nil then ev.badTime = true end
        if ev.problem == nil and (tErr ~= nil or qErr ~= nil) then
            ev.problem = tErr or qErr
            ev.badRow = i
        end
        if q == nil or sumBad then
            sumBad = true
            ev.rowCum[i] = nil
        else
            sum = sum + q
            ev.rowCum[i] = sum
            if off ~= nil then
                if at >= off then
                    ev.opened, ev.current = sum, i
                elseif ev.upcoming == nil and usedOk and sum > ev.used then
                    ev.upcoming = { off = off, qty = q, sum = sum }
                end
                encodedParts[#encodedParts + 1] = tostring(off) .. ":" .. tostring(q)
            end
        end
    end
    if sumBad then
        ev.sum = nil
    else
        ev.sum = sum
    end
    if ev.problem == nil and capOk then
        if len == 0 then
            ev.problem = getText(T .. "Admin_Shop_SchedErrCount", amountText(math.max(1, maxCount)))
        elseif sumBad then
            ev.problem = getText(T .. "Admin_Shop_SchedErrQty", "1")
        elseif sum > cap then
            ev.problem = getText(T .. "Admin_Shop_SchedErrOver", amountText(sum - cap))
        elseif sum < cap then
            ev.problem = getText(T .. "Admin_Shop_SchedErrUnder", amountText(cap - sum))
        end
    end
    ev.canAdd = capOk and not ev.countPending and not ev.badTime and len < cap and len < DAY
    ev.canApply = ev.problem == nil
    if ev.canApply and #encodedParts == len then
        ev.encoded = table.concat(encodedParts, ",")
    end
    singleSimText(ev, resetMin, state)
    return ev
end

local function buildBatchItemRows(items, n, mode)
    local out, badZero, badShort = {}, nil, nil
    for _, item in ipairs(items) do
        local cap = math.max(0, math.floor(tonumber(item.cap) or 0))
        local entry = { id = item.id, name = item.name, cap = cap, status = "ok", token = "textMuted", note = "" }
        if mode ~= "custom" then
            entry.note = cap > 0 and amountText(cap) or tr("Admin_Set_Unlimited")
        elseif cap <= 0 then
            entry.status = "zero"
            entry.token = "errorText"
            entry.note = tr("Admin_Shop_SchedBatchNeedCap")
            if badZero == nil then badZero = item.name end
        elseif n > 0 and cap < n then
            entry.status = "short"
            entry.token = "errorText"
            entry.note = getText(T .. "Admin_Shop_SchedBatchShortTag", amountText(cap), tostring(n))
            if badShort == nil then badShort = { name = item.name, cap = cap } end
        elseif n > 0 then
            local base = math.floor(cap / n)
            local rem = cap - base * n
            if rem == 0 then
                entry.note = getText(T .. "Admin_Shop_SchedBatchItemShare", amountText(cap), amountText(base))
            else
                local hi = api.share(cap, n, 1)
                entry.note = getText(T .. "Admin_Shop_SchedBatchItemSplit",
                    amountText(cap), tostring(rem), amountText(hi), amountText(base))
            end
            entry.token = "text"
        end
        out[#out + 1] = entry
    end
    -- Keep the same item order before and after a group repair.
    return out, badZero, badShort
end

function S.evaluateBatch(state, resetMin)
    local mode = state.mode or "keep"
    local items = state.items or {}
    local slots = state.slots or {}
    local len = #slots
    local ev = {
        mode = mode, problem = nil, badRow = 0, badTime = false,
        countErr = nil, countPending = false, countNum = nil,
        rowTimeErr = {}, rowNextDay = {}, rowOffset = {},
        canSplit = false, canAdd = false, canApply = false,
        encoded = nil,
    }
    local minCap, hasZero = nil, false
    for _, item in ipairs(items) do
        local c = math.max(0, math.floor(tonumber(item.cap) or 0))
        if c <= 0 then hasZero = true
        elseif minCap == nil or c < minCap then minCap = c end
    end
    if mode == "keep" then
        ev.itemRows = buildBatchItemRows(items, 0, mode)
        ev.canApply = true
        ev.encoded = nil
        return ev
    end
    if mode == "clear" then
        ev.itemRows = buildBatchItemRows(items, 0, mode)
        ev.canApply = true
        ev.encoded = ""
        return ev
    end
    if mode == "random" then
        -- One rule, each product against its own cap; one product out of range refuses the group.
        local rv = S.evaluateRandom(state.rand, resetMin)
        local rows, firstBad = {}, nil
        for _, item in ipairs(items) do
            local cap = math.max(0, math.floor(tonumber(item.cap) or 0))
            local entry = { id = item.id, name = item.name, cap = cap, status = "ok", token = "text", note = amountText(cap) }
            local bad = nil
            if cap <= 0 then
                entry.note = tr("Admin_Shop_SchedBatchNeedCap")
                bad = getText(T .. "Admin_Shop_RandBatchZero", item.name)
            elseif rv.text ~= nil and (cap < rv.lo or cap > rv.hi) then
                entry.note = getText(T .. "Admin_Shop_RandItemBad", amountText(cap), amountText(rv.lo), amountText(rv.hi))
                bad = getText(T .. "Admin_Shop_RandBatchCap", item.name, amountText(cap), amountText(rv.lo), amountText(rv.hi))
            end
            if bad ~= nil then
                entry.status, entry.token = "bad", "errorText"
                firstBad = firstBad or bad
            end
            rows[#rows + 1] = entry
        end
        ev.rand, ev.itemRows = rv, rows
        if state.capChanged then
            ev.problem = tr("Admin_Shop_RandBatchCapConflict")
        else
            ev.problem = rv.problem or firstBad
        end
        ev.canApply = ev.problem == nil and rv.text ~= nil
        if ev.canApply then ev.encoded = rv.text end
        return ev
    end
    local maxCount = (not hasZero and minCap ~= nil) and math.min(DAY, minCap) or DAY
    local cn = validInt(state.countText, 1, DAY)
    local checkN = cn ~= nil and cn or len
    local itemRows, badZero, badShort = buildBatchItemRows(items, checkN, mode)
    ev.itemRows = itemRows
    if cn == nil then
        ev.countErr = getText(T .. "Admin_Shop_SchedErrCount", amountText(math.max(1, maxCount)))
    elseif badShort ~= nil and cn > badShort.cap then
        ev.countErr = getText(T .. "Admin_Shop_SchedBatchShort",
            badShort.name, amountText(badShort.cap), tostring(cn))
    end
    ev.countNum = cn
    ev.countPending = ev.countErr ~= nil or cn ~= len
    ev.canReflow = not hasZero and not state.capChanged and minCap ~= nil
    ev.canSplit = ev.countErr == nil and ev.canReflow
    if ev.canReflow and badShort and cn then ev.fixCount = maxCount end
    if state.capChanged then
        ev.problem = tr("Admin_Shop_SchedBatchCapConflict")
    elseif badZero ~= nil then
        ev.problem = getText(T .. "Admin_Shop_SchedBatchZero", badZero)
    elseif badShort ~= nil then
        ev.problem = getText(T .. "Admin_Shop_SchedBatchShort",
            badShort.name, amountText(badShort.cap), tostring(checkN))
    elseif ev.countPending then
        ev.problem = ev.countErr or getText(T .. "Admin_Shop_SchedSplitPending", tostring(len))
    end
    local prevOff = -1
    local encodedParts = {}
    for i = 1, len do
        local row = slots[i]
        local off = S.offsetFromText(row.time, resetMin)
        local tErr = nil
        if off == nil then
            tErr = getText(T .. "Admin_Shop_SchedErrTime", tostring(i))
        elseif off <= prevOff then
            tErr = getText(T .. "Admin_Shop_SchedErrOrder", tostring(i))
        end
        if off ~= nil then
            prevOff = math.max(prevOff, off)
            ev.rowOffset[i] = off
            ev.rowNextDay[i] = (resetMin + off) >= DAY
            encodedParts[#encodedParts + 1] = tostring(off)
        end
        ev.rowTimeErr[i] = tErr
        if tErr ~= nil then ev.badTime = true end
        if ev.problem == nil and tErr ~= nil then
            ev.problem = tErr
            ev.badRow = i
        end
    end
    if ev.problem == nil and len == 0 then
        ev.problem = getText(T .. "Admin_Shop_SchedErrCount", amountText(math.max(1, maxCount)))
    end
    ev.canAdd = ev.canReflow and not ev.countPending and not ev.badTime and len < maxCount
    ev.canApply = ev.problem == nil and #encodedParts == len and len > 0
    if ev.canApply then ev.encoded = table.concat(encodedParts, ",") end
    return ev
end

-- ---------- scrolling body host ----------

local Body = ISPanel:derive("MinidoracatEconomySchedBody")

function Body:maxScrollOffset()
    return math.max(0, (self.contentH or 0) - self.height)
end

function Body:getScrollHeight() return self.contentH or 0 end
function Body:getScrollAreaHeight() return self.height end
function Body:getYScroll() return -(self.scrollOffset or 0) end
function Body:setYScroll(value) self:setScrollOffset(-value) end

function Body:setScrollOffset(offset)
    local clamped = math.max(0, math.min(offset, self:maxScrollOffset()))
    if clamped == self.scrollOffset then return end
    self.scrollOffset = clamped
    if self.modal then self.modal:placeBody(false) end
end

function Body:scrollTo(control)
    if type(control) ~= "table" then return false end
    if control.ecFormY == nil then return false end
    local h = self.height
    local ctlTop = control.ecFormY
    local ctlBottom = ctlTop + (control.ecFormH or 0)
    local top = control.ecFormLabelY or ctlTop
    if ctlBottom - top > h then top = ctlTop end
    local offset = self.scrollOffset or 0
    if ctlBottom - ctlTop >= h or top < offset then
        self:setScrollOffset(top)
    elseif ctlBottom > offset + h then
        self:setScrollOffset(ctlBottom - h)
    end
    offset = self.scrollOffset or 0
    return ctlTop >= offset and ctlBottom <= offset + h
end

function Body:onMouseWheel(del)
    self:setScrollOffset((self.scrollOffset or 0) + del * lineH() * 3)
    return true
end

function Body:prerender()
    local paint = self.paint
    if not paint then return end
    self.vscroll:updatePos()
    local br = U.color("border")
    local surf = U.color("surfaceTitle")
    local h = self.height
    for _, box in ipairs(paint.boxes) do
        local y0 = math.max(0, box.y)
        local y1 = math.min(h, box.y + box.h)
        if y1 > y0 then
            self:drawRect(box.x, y0, box.w, y1 - y0, surf.a, surf.r, surf.g, surf.b)
            self:drawRect(box.x, y0, 1, y1 - y0, br.a, br.r, br.g, br.b)
            self:drawRect(box.x + box.w - 1, y0, 1, y1 - y0, br.a, br.r, br.g, br.b)
            if box.y >= 0 then self:drawRect(box.x, box.y, box.w, 1, br.a, br.r, br.g, br.b) end
            if box.y + box.h <= h then self:drawRect(box.x, box.y + box.h - 1, box.w, 1, br.a, br.r, br.g, br.b) end
        end
    end
    for _, bar in ipairs(paint.bars) do
        local c = U.color(bar.token)
        self:drawRect(bar.x, bar.y, bar.w, bar.h, c.a, c.r, c.g, c.b)
    end
    for _, e in ipairs(paint.texts) do
        if e.right then
            textRight(self, e.text, e.x, e.y, e.token, e.font)
        else
            text(self, e.text, e.x, e.y, e.token, e.font)
        end
    end
end

function Body:render() end

-- ---------- overlay panel ----------

local Modal = ISPanel:derive("MinidoracatEconomyShopSchedule")

function Modal:key(key) return say(self.restock, key) end
function Modal:word(key) return tr(self:key(key)) end

local function styleEntry(entry, bad, tip)
    if entry == nil then return end
    local bg = U.color(bad and "errorSurface" or "well")
    local br = U.color(bad and "errorText" or "border")
    entry.backgroundColor = { r = bg.r, g = bg.g, b = bg.b, a = bad and 0.95 or 0.9 }
    entry.borderColor = { r = br.r, g = br.g, b = br.b, a = 1 }
    entry.tooltip = bad and tip or nil
end

local function makeBodyEntry(modal, maxLen, onEnter)
    local e = U.newNativeEntry(80, entryH(), { maxLen = maxLen })
    e.target = modal
    e.onTextChangeFunction = Modal.onInputChanged
    if onEnter ~= nil then e.onCommandEntered = onEnter end
    modal.body:addChild(e)
    modal.bodyEntries[#modal.bodyEntries + 1] = e
    modal.bodyControls[#modal.bodyControls + 1] = e
    return e
end

local function makeBodyChip(modal, label, handler)
    local b = Button.create(0, 0, tw(label) + 24, chipH(), label, modal, handler, "chip")
    modal.body:addChild(b)
    modal.bodyControls[#modal.bodyControls + 1] = b
    return b
end

function Modal:createChildren()
    local ch = chipH()
    self.closeButton = Button.create(0, 0, ch, ch, "X", self, Modal.onCancelClick, "chip")
    self.closeButton.fullTitle = tr("Admin_Cancel")
    self:addChild(self.closeButton)

    self.cancelButton = Button.create(0, 0, tw(tr("Admin_Cancel")) + 24, ch,
        tr("Admin_Cancel"), self, Modal.onCancelClick, "chip")
    self:addChild(self.cancelButton)
    self.applyButton = Button.create(0, 0, tw(tr("Admin_Shop_SchedApply")) + 24, ch,
        tr("Admin_Shop_SchedApply"), self, Modal.onApplyClick, "primary")
    self:addChild(self.applyButton)
    self.retryButton = Button.create(0, 0, tw(tr("Admin_Shop_SchedRetry")) + 24, ch,
        tr("Admin_Shop_SchedRetry"), self, Modal.onRetryClick, "chip")
    self:addChild(self.retryButton)

    self.body = ISPanel:new(0, 0, 200, 100)
    setmetatable(self.body, Body)
    self.body.background = false
    self.body.modal = self
    self.body.scrollOffset = 0
    self.body:initialise()
    self.body:instantiate()
    self:addChild(self.body)
    self.body.vscroll = ISScrollBar:new(self.body, true)
    self.body.vscroll:initialise()
    self.body:addChild(self.body.vscroll)
    self.body.vscroll:setAnchorLeft(true)
    self.body.vscroll:setAnchorRight(false)
    self.body.vscroll:setAnchorBottom(false)

    self.bodyControls = {}
    self.bodyEntries = {}

    self.modeKeepButton = makeBodyChip(self, tr("Admin_Shop_SchedKeep"), Modal.onModeKeep)
    self.modeAllButton = makeBodyChip(self, tr("Admin_Shop_SchedAllDay"), Modal.onModeAll)
    self.modeCustomButton = makeBodyChip(self, tr("Admin_Shop_SchedCustom"), Modal.onModeCustom)
    self.modeRandomButton = makeBodyChip(self, tr("Admin_Shop_RandMode"), Modal.onModeRandom)
    self.randomEntries = {}
    for _, key in ipairs(S.RANDOM_KEYS) do
        local time = key == "start" or key == "finish"
        local maxLen = time and 5 or ((key == "minQ" or key == "maxQ") and 7 or 4)
        local e = makeBodyEntry(self, maxLen, time and function(entry)
            if entry.target then entry.target:normalizeTimeEntry(entry) end
        end or nil)
        e.ecRand = key
        if time then e.ecCol = "time" end
        self.randomEntries[key] = e
    end

    self.countEntry = makeBodyEntry(self, 4, function(entry)
        if entry.target then entry.target:onSplitClick() end
    end)
    self.splitButton = makeBodyChip(self, tr("Admin_Shop_SchedSplitBtn"), Modal.onSplitClick)
    self.splitButton.tooltip = tr("Admin_Shop_SchedSplitHint")
    self.quickButtons = {}
    for n = 2, 4 do
        local button = makeBodyChip(self, getText(T .. "Admin_Shop_SchedEvery", tostring(24 / n)), Modal.onQuick)
        button.ecCount = n
        self.quickButtons[#self.quickButtons + 1] = button
    end
    self.undoButton = makeBodyChip(self, tr("Admin_Shop_SchedUndo"), Modal.onUndo)
    self.fixButton = makeBodyChip(self, "", Modal.onFixCount)

    self.prevPageButton = makeBodyChip(self, tr("Market_Prev"), Modal.onPrevPage)
    self.pageCombo = newCombo(self, Modal.onPagePicked)
    self.body:addChild(self.pageCombo)
    self.bodyControls[#self.bodyControls + 1] = self.pageCombo
    self.nextPageButton = makeBodyChip(self, tr("Market_Next"), Modal.onNextPage)

    self.slotRows = {}
    for k = 1, PAGE_SIZE do
        local timeEntry = makeBodyEntry(self, 5, function(entry)
            if entry.target then entry.target:normalizeTimeEntry(entry) end
        end)
        timeEntry.ecSlotRow = k
        timeEntry.ecCol = "time"
        local qtyEntry = makeBodyEntry(self, 7, nil)
        qtyEntry.ecSlotRow = k
        qtyEntry.ecCol = "qty"
        local remBtn = makeBodyChip(self, tr("Wanted_RemoveOption"), Modal.onRemoveRow)
        remBtn.ecSlotRow = k
        self.slotRows[k] = { timeEntry = timeEntry, qtyEntry = qtyEntry, removeButton = remBtn }
    end

    self.addRowButton = makeBodyChip(self, tr("Admin_Shop_SchedAddRow"), Modal.onAddRow)
    self.equalButton = makeBodyChip(self, tr("Admin_Shop_SchedEqual"), Modal.onEqualClick)
    self.goBadButton = makeBodyChip(self, tr("Admin_Shop_SchedGoBad"), Modal.onGoBad)

    self.capEntry = makeBodyEntry(self, 7, nil)
    self.capEntry.ecField = "capText"
    self.usedEntry = makeBodyEntry(self, 7, nil)
    self.usedEntry.ecField = "usedText"

    local ui = U.framework
    if ui ~= nil and ui.CAPABILITIES and ui.CAPABILITIES.slider == true and ui.Slider ~= nil then
        local sl = ui.Slider.new({
            x = 0, y = 0, width = 200, height = math.max(22, fontH.small + 6),
            min = 0, max = DAY - 1, step = 1, value = 0,
            theme = U.theme, target = self, onChange = Modal.onSimSlide,
            tooltip = tr("Admin_Shop_SchedSliderLabel"),
        })
        sl.onMouseWheel = function(s, del)
            if not s._enabled then return false end
            local delta = shiftDown() and 1 or 15
            s:setValue(s._value + (del < 0 and delta or -delta), false)
            return true
        end
        sl.onFocusKey = function(s, key)
            if not s._enabled then return false end
            local delta = shiftDown() and 1 or 15
            if key == Keyboard.KEY_LEFT then
                s:setValue(s._value - delta, false)
            elseif key == Keyboard.KEY_RIGHT then
                s:setValue(s._value + delta, false)
            elseif key == Keyboard.KEY_HOME then
                s:setValue(s.min, false)
            elseif key == Keyboard.KEY_END then
                s:setValue(s.max, false)
            else
                return false
            end
            return true
        end
        self.simSlider = sl
        self.body:addChild(sl)
        self.bodyControls[#self.bodyControls + 1] = sl
    end
end

-- ---------- state opening & closing ----------

function Modal:isOpen()
    return self:getIsVisible()
end

function Modal:unfocusInputs()
    for _, e in ipairs(self.bodyEntries) do
        pcall(e.unfocus, e)
        e.ecPrevFocused = false
    end
    closeCombo(self.pageCombo)
    releaseSlider(self.simSlider)
end

function Modal:notifyKeyboard()
    if C.Keyboard and self.page and self.page.owner and self.page.owner.owner then
        pcall(C.Keyboard.invalidate, self.page.owner.owner)
    end
end

function Modal:close(silent)
    if not self:getIsVisible() then return end
    self:unfocusInputs()
    ISPanel.setVisible(self, false)
    self.phase = "closed"
    self.ev = nil
    self:notifyKeyboard()
    if not silent and self.onCancelCb then
        local cb = self.onCancelCb
        self.onCancelCb, self.onApplyCb, self.onRetryCb = nil, nil, nil
        cb()
    end
end

function Modal:openLoading(opts)
    self.phase = "loading"
    self.kind = "single"
    self.restock = opts.restock == true
    self.itemName = opts.itemName or ""
    self.qtyText = opts.qtyText or ""
    self.resetMin = opts.resetMin or 0
    self.zoneMin = opts.zoneMin or 0
    self.canWrite = opts.canWrite == true
    self.baseMoved = opts.baseMoved == true
    self.loadMessage = tr("Admin_Loading")
    self.loadStale = false
    self.today, self.todayStored = nil, nil
    self.onApplyCb = opts.onApply
    self.onCancelCb = opts.onCancel
    self.onRetryCb = opts.onRetry
    self.body.scrollOffset = 0
    ISPanel.setVisible(self, true)
    self:layout()
    self:notifyKeyboard()
    if C.Keyboard then pcall(C.Keyboard.focusControl, self.cancelButton, true) end
end

function Modal:onLoadError(message, stale)
    if not self:getIsVisible() then return end
    self.phase = "error"
    self.loadMessage = tostring(message or "")
    self.loadStale = stale == true
    self:layout()
    self:notifyKeyboard()
end

function Modal:openSingle(opts)
    self.phase = "edit"
    self.kind = "single"
    self.restock = opts.restock == true
    self.itemName = opts.itemName or ""
    self.qtyText = opts.qtyText or ""
    self.resetMin = opts.resetMin or 0
    self.zoneMin = opts.zoneMin or 0
    self.canWrite = opts.canWrite == true
    self.baseMoved = opts.baseMoved == true
    self.onApplyCb = opts.onApply
    self.onCancelCb = opts.onCancel
    self.onRetryCb = nil
    local random = S.isRandomText(opts.schedule)
    local slots = (not random and S.parseSchedule(opts.schedule or "", self.resetMin)) or {}
    local multi = #slots > 0
    -- opts.stored/today/day come from the server's schedule read; a new SKU has none.
    self.todayStored = opts.stored
    self.today = S.todayTable(opts.stored, opts.today, opts.day, opts.used, opts.nowOffset)
    self.state = {
        restock = self.restock,
        capText = tostring(opts.capText or "0"),
        usedText = tostring(math.max(0, math.floor(tonumber(opts.used) or 0))),
        multi = multi,
        random = random,
        rand = S.randomState(opts.schedule, self.resetMin),
        countText = tostring(multi and #slots or 2),
        slots = slots,
        page = 1,
        atOffset = math.max(0, math.min(DAY - 1, math.floor(tonumber(opts.nowOffset) or 0))),
    }
    self.body.scrollOffset = 0
    self.lastPages = -1
    self.lastLen = -1
    self:syncAllEntries()
    if self.simSlider then self.simSlider:setValue(self.state.atOffset, true) end
    ISPanel.setVisible(self, true)
    self:recalc()
    self:layout()
    self:notifyKeyboard()
    if C.Keyboard then
        local first = self.canWrite and self.modeAllButton or self.cancelButton
        pcall(C.Keyboard.focusControl, first, true)
    end
end

function Modal:onLoaded(opts)
    if not self:getIsVisible() then return end
    self:openSingle(opts)
end

function Modal:openBatch(opts)
    self.phase = "edit"
    self.kind = "batch"
    self.restock = opts.restock == true
    self.itemName = ""
    self.qtyText = ""
    self.resetMin = opts.resetMin or 0
    self.zoneMin = opts.zoneMin or 0
    self.canWrite = opts.canWrite == true
    self.baseMoved = opts.baseMoved == true
    self.onApplyCb = opts.onApply
    self.onCancelCb = opts.onCancel
    self.onRetryCb = nil
    self.today, self.todayStored = nil, nil
    local mode = opts.mode or "keep"
    local slots = {}
    if mode == "custom" then
        slots = S.parseTimes(opts.times or "", self.resetMin) or {}
    end
    self.state = {
        mode = mode,
        rand = S.randomState(mode == "random" and opts.times or nil, self.resetMin),
        items = opts.items or {},
        capChanged = opts.capChanged == true,
        countText = tostring(#slots > 0 and #slots or 2),
        slots = slots,
        page = 1,
    }
    self.body.scrollOffset = 0
    self.lastPages = -1
    self.lastLen = -1
    self:syncAllEntries()
    ISPanel.setVisible(self, true)
    self:recalc()
    self:layout()
    self:notifyKeyboard()
    if C.Keyboard then
        local first = self.canWrite and self.modeKeepButton or self.cancelButton
        pcall(C.Keyboard.focusControl, first, true)
    end
end

-- ---------- syncing entries & pagination ----------

function Modal:totalPages()
    local len = self.state and self.state.slots and #self.state.slots or 0
    return math.max(1, math.ceil(len / PAGE_SIZE))
end

function Modal:syncPageCombo()
    local pages = self:totalPages()
    local len = self.state and self.state.slots and #self.state.slots or 0
    if self.state.page > pages then self.state.page = pages end
    if self.state.page < 1 then self.state.page = 1 end
    if pages ~= self.lastPages or len ~= self.lastLen then
        closeCombo(self.pageCombo)
        self.pageCombo:clear()
        for p = 1, pages do
            local a = (p - 1) * PAGE_SIZE + 1
            local b = math.min(len, p * PAGE_SIZE)
            self.pageCombo:addOptionWithData(getText(T .. "Admin_Shop_SchedPage", tostring(a), tostring(b)), p)
        end
        self.lastPages = pages
        self.lastLen = len
    end
    self.pageCombo.selected = self.state.page
end

local function writeEntry(e, val)
    val = tostring(val or "")
    setEntryText(e, val)
    e.ecSeenText = val
end

function Modal:syncVisibleSlotEntries()
    local st = self.state
    if st == nil then return end
    local startIdx = (st.page - 1) * PAGE_SIZE
    for k = 1, PAGE_SIZE do
        local idx = startIdx + k
        local slot = st.slots[idx]
        local row = self.slotRows[k]
        row.slotIndex = slot ~= nil and idx or nil
        if slot ~= nil then
            writeEntry(row.timeEntry, slot.time or "")
            if self.kind == "single" then writeEntry(row.qtyEntry, slot.qty or "") end
        else
            writeEntry(row.timeEntry, "")
            writeEntry(row.qtyEntry, "")
        end
    end
    self:syncPageCombo()
end

function Modal:syncAllEntries()
    local st = self.state
    if st == nil then return end
    writeEntry(self.countEntry, st.countText or "")
    for key, e in pairs(self.randomEntries) do writeEntry(e, st.rand and st.rand[key] or "") end
    if self.kind == "single" then
        writeEntry(self.capEntry, st.capText or "0")
        writeEntry(self.usedEntry, st.usedText or "0")
    end
    self:syncVisibleSlotEntries()
end

function Modal:recalc()
    if self.phase ~= "edit" or self.state == nil then
        self.ev = nil
        return
    end
    if self.kind == "single" then
        self.ev = S.evaluateSingle(self.state, self.resetMin)
    else
        self.ev = S.evaluateBatch(self.state, self.resetMin)
    end
    self:applyVisualStates()
end

function Modal:setBaseMoved(moved)
    local flag = moved == true
    if self.baseMoved == flag then return end
    self.baseMoved = flag
    if self:getIsVisible() then
        self:applyVisualStates()
        self:placeBody(true)
    end
end

local function isCustom(st)
    return st.multi or st.mode == "custom"
end

local function isRandom(st)
    return st.random == true or st.mode == "random"
end

local function isEvenSplit(st, ev, n)
    if #st.slots ~= n or ev.countNum ~= n then return false end
    for i, slot in ipairs(st.slots) do
        if ev.rowOffset[i] ~= math.floor(DAY * (i - 1) / n) then return false end
        if st.multi and validInt(slot.qty, 1, CAP_MAX) ~= api.share(ev.cap, n, i) then return false end
    end
    return true
end

function Modal:applyVisualStates()
    local ev = self.ev
    local st = self.state
    local w = self.canWrite and not self.baseMoved
    if self.phase ~= "edit" or ev == nil or st == nil then
        self.applyButton:setEnable(false)
        self.retryButton:setEnable(self.phase == "error" and not self.loadStale and self.onRetryCb ~= nil)
        return
    end
    local custom, random = isCustom(st), isRandom(st)
    local randErr = random and ev.rand and ev.rand.fieldErr or {}
    for key, e in pairs(self.randomEntries) do
        setEntryEditable(e, w and random)
        styleEntry(e, randErr[key] ~= nil, randErr[key])
    end
    self.modeRandomButton.active = random
    if self.kind == "single" then
        self.modeAllButton.active = not st.multi and not random
        self.modeCustomButton.active = st.multi
        self.modeAllButton:setEnable(w)
        self.modeCustomButton:setEnable(w and ev.capOk and ev.cap > 0)
        self.modeRandomButton:setEnable(w and ev.capOk and ev.cap > 0)
        local capBad = (not ev.capOk) or ((st.multi or random) and ev.cap == 0) or ev.capErr ~= nil
        local capTip = (not ev.capOk) and getText(T .. self:key("Admin_Shop_SchedErrCap"), amountText(CAP_MAX))
            or ev.capErr or self:word("Admin_Shop_SchedErrCapZero")
        styleEntry(self.capEntry, capBad, capTip)
        styleEntry(self.usedEntry, not ev.usedOk, getText(T .. "Admin_Shop_SchedErrUsed", amountText(CAP_MAX)))
        setEntryEditable(self.capEntry, w)
        setEntryEditable(self.usedEntry, true)
        if self.simSlider then self.simSlider:setEnabled(true) end
    else
        self.modeKeepButton.active = st.mode == "keep"
        self.modeAllButton.active = st.mode == "clear"
        self.modeCustomButton.active = st.mode == "custom"
        self.modeKeepButton:setEnable(w)
        self.modeAllButton:setEnable(w)
        self.modeCustomButton:setEnable(w)
        self.modeRandomButton:setEnable(w)
    end
    styleEntry(self.countEntry, custom and ev.countErr ~= nil, ev.countErr)
    setEntryEditable(self.countEntry, w and custom)
    self.splitButton:setEnable(w and custom and ev.canSplit)
    for _, b in ipairs(self.quickButtons) do
        b.active = custom and isEvenSplit(st, ev, b.ecCount)
        b:setEnable(w and custom and (ev.canReflow or (st.multi and ev.cap >= b.ecCount)) == true)
    end
    self.undoButton:setEnable(w and custom and st.undo ~= nil)
    self.fixButton:setEnable(w and custom and ev.fixCount ~= nil)
    local pages = self:totalPages()
    self.prevPageButton:setEnable(custom and st.page > 1)
    self.nextPageButton:setEnable(custom and st.page < pages)
    self.pageCombo:setEnabled(custom and pages > 1)
    local len = #st.slots
    for k = 1, PAGE_SIZE do
        local row = self.slotRows[k]
        local idx = row.slotIndex
        local active = custom and idx ~= nil
        setEntryEditable(row.timeEntry, w and active)
        styleEntry(row.timeEntry, active and ev.rowTimeErr[idx] ~= nil, active and ev.rowTimeErr[idx] or nil)
        if self.kind == "single" then
            setEntryEditable(row.qtyEntry, w and active)
            styleEntry(row.qtyEntry, active and ev.rowQtyErr[idx] ~= nil, active and ev.rowQtyErr[idx] or nil)
        end
        row.removeButton:setEnable(w and active and len > 1)
    end
    self.addRowButton:setEnable(w and custom and ev.canAdd)
    self.equalButton:setEnable(w and self.kind == "single" and custom and ev.canEqual)
    self.goBadButton:setEnable(custom and ev.badRow > 0)
    self.applyButton:setEnable(w and ev.canApply)
end

-- ---------- interactive actions ----------

function Modal:onInputChanged(entry)
    if self.phase ~= "edit" or self.state == nil then return end
    local val = entryText(entry)
    entry.ecSeenText = val
    if entry ~= self.usedEntry then self.state.undo = nil end
    if entry == self.countEntry then
        self.state.countText = val
    elseif entry.ecRand ~= nil then
        self.state.rand[entry.ecRand] = val
    elseif entry.ecField ~= nil then
        self.state[entry.ecField] = val
    elseif entry.ecSlotRow ~= nil then
        local row = self.slotRows[entry.ecSlotRow]
        local slot = row and row.slotIndex and self.state.slots[row.slotIndex] or nil
        if slot ~= nil then slot[entry.ecCol] = val end
    end
    local fix = self.ev and self.ev.fixCount
    self:recalc()
    self:placeBody(true)
    if fix ~= self.ev.fixCount then self:notifyKeyboard() end
end

function Modal:normalizeTimeEntry(entry)
    if self.phase ~= "edit" or self.state == nil or entry == nil then return end
    local row = entry.ecSlotRow and self.slotRows[entry.ecSlotRow] or nil
    local slot = row and row.slotIndex and self.state.slots[row.slotIndex] or nil
    local field = "time"
    if entry.ecRand ~= nil then slot, field = self.state.rand, entry.ecRand end
    if slot == nil then return end
    local parsed = api.parseTime(trimText(entryText(entry)))
    if parsed == nil then return end
    local norm = api.time(parsed)
    if norm ~= entryText(entry) then
        writeEntry(entry, norm)
        slot[field] = norm
        self:recalc()
        self:placeBody(true)
    end
end

function Modal:onSimSlide(value)
    if self.phase ~= "edit" or self.kind ~= "single" or self.state == nil then return end
    self.state.atOffset = math.max(0, math.min(DAY - 1, math.floor(tonumber(value) or 0)))
    self:recalc()
    self:placeBody(false)
end

function Modal:jumpToSlot(slotIndex, focusCol)
    local st = self.state
    if st == nil or #st.slots == 0 then return end
    local idx = math.max(1, math.min(#st.slots, slotIndex))
    st.page = math.floor((idx - 1) / PAGE_SIZE) + 1
    self:syncVisibleSlotEntries()
    self:recalc()
    self:layout()
    local k = idx - (st.page - 1) * PAGE_SIZE
    local row = self.slotRows[k]
    if row ~= nil then
        local target = (focusCol == "qty" and self.kind == "single") and row.qtyEntry or row.timeEntry
        if target ~= nil then
            self.body:scrollTo(target)
            if C.Keyboard then pcall(C.Keyboard.focusControl, target, true) end
        end
    end
end

function Modal:onModeKeep()
    if not self.canWrite or self.baseMoved or self.kind ~= "batch" or self.state == nil then return end
    self.state.mode = "keep"
    self:recalc()
    self:layout()
    self:notifyKeyboard()
end

function Modal:onModeAll()
    if not self.canWrite or self.baseMoved or self.state == nil then return end
    if self.kind == "single" then
        self.state.multi = false
        self.state.random = false
    else
        self.state.mode = "clear"
    end
    self:recalc()
    self:layout()
    self:notifyKeyboard()
end

function Modal:onModeRandom()
    if not self.canWrite or self.baseMoved or self.state == nil then return end
    if self.kind == "single" then
        local cap = validInt(self.state.capText, 0, CAP_MAX)
        if cap == nil or cap <= 0 then return end
        self.state.multi = false
        self.state.random = true
    else
        self.state.mode = "random"
    end
    self.body.scrollOffset = 0
    self:recalc()
    self:layout()
    self:notifyKeyboard()
end

function Modal:onModeCustom()
    if not self.canWrite or self.baseMoved or self.state == nil then return end
    if self.kind == "single" then
        local cap = validInt(self.state.capText, 0, CAP_MAX)
        if cap == nil or cap <= 0 then return end
        self.state.multi = true
        self.state.random = false
        if #self.state.slots == 0 then
            local n = math.min(2, cap)
            self.state.slots = S.splitSlots(cap, n, self.resetMin, true)
            self.state.countText = tostring(n)
            self.state.page = 1
            self:syncAllEntries()
        end
    else
        self.state.mode = "custom"
        if #self.state.slots == 0 then
            local minCap = nil
            for _, item in ipairs(self.state.items) do
                local c = math.floor(tonumber(item.cap) or 0)
                if c > 0 and (minCap == nil or c < minCap) then minCap = c end
            end
            local n = (minCap ~= nil and minCap < 2) and 1 or 2
            self.state.slots = S.splitSlots(0, n, self.resetMin, false)
            self.state.countText = tostring(n)
            self.state.page = 1
            self:syncAllEntries()
        end
    end
    self:recalc()
    self:layout()
    self:notifyKeyboard()
end

local function refreshRows(modal)
    modal:syncAllEntries()
    modal:recalc()
    modal:layout()
    modal:notifyKeyboard()
end

function Modal:reflow(n, fixing)
    local st, ev = self.state, self.ev
    if not self.canWrite or self.baseMoved or not st or not isCustom(st) or not n then return end
    if st.multi then
        if n > ev.cap then return end
    elseif not ev.canReflow then return end
    if isEvenSplit(st, ev, n) then return end
    -- splitSlots replaces the table. Keep the previous raw inputs, not a lossy encoded schedule.
    st.undo = { slots = st.slots, page = st.page, count = fixing and st.countText or tostring(#st.slots), fixing = fixing }
    st.slots = S.splitSlots(ev.cap, n, self.resetMin, st.multi)
    st.countText, st.page = tostring(n), 1
    self.body.scrollOffset = 0
    refreshRows(self)
end

function Modal:onSplitClick()
    if self.ev and self.ev.canSplit then self:reflow(self.ev.countNum, false) end
end

function Modal:onQuick(button)
    self:reflow(button.ecCount, false)
end

function Modal:onFixCount()
    if self.ev then self:reflow(self.ev.fixCount, true) end
end

function Modal:onUndo()
    local st = self.state
    if not self.canWrite or self.baseMoved or not st or not isCustom(st) or not st.undo then return end
    st.slots, st.page, st.countText = st.undo.slots, st.undo.page, st.undo.count
    st.undo = nil
    refreshRows(self)
end

function Modal:onEqualClick()
    if not self.canWrite or self.baseMoved or self.kind ~= "single" or self.state == nil or self.ev == nil or not self.ev.canEqual then
        return
    end
    self.state.undo = nil
    local slots = self.state.slots
    local n = #slots
    for i = 1, n do
        slots[i].qty = tostring(api.share(self.ev.cap, n, i))
    end
    self:syncVisibleSlotEntries()
    self:recalc()
    self:placeBody(false)
end

function Modal:onAddRow()
    if not self.canWrite or self.baseMoved or self.state == nil or self.ev == nil or not self.ev.canAdd then return end
    local slots = self.state.slots
    local len = #slots
    local taken = {}
    for i = 1, len do
        local off = S.offsetFromText(slots[i].time, self.resetMin)
        if off == nil then return end
        taken[i] = off
    end
    local newOff = 0
    if len > 0 then
        newOff = taken[len] + 1
        if newOff >= DAY then
            newOff = nil
            for i = 1, len do
                if taken[i] > i - 1 then newOff = i - 1; break end
            end
            if newOff == nil then return end
        end
    end
    local pos = len + 1
    for i = 1, len do
        if taken[i] > newOff then pos = i; break end
    end
    local clock = S.clockForOffset(self.resetMin, newOff)
    local row
    if self.kind == "single" then
        local spare = self.ev.sum ~= nil and (self.ev.cap - self.ev.sum) or 0
        row = { time = clock, qty = spare > 0 and tostring(spare) or "" }
    else
        row = { time = clock }
    end
    self.state.undo = nil
    table.insert(slots, pos, row)
    self.state.countText = tostring(#slots)
    writeEntry(self.countEntry, self.state.countText)
    self:jumpToSlot(pos, self.kind == "single" and "qty" or "time")
end

function Modal:onRemoveRow(button)
    if not self.canWrite or self.baseMoved or self.state == nil then return end
    local k = button and button.ecSlotRow or nil
    local row = k and self.slotRows[k] or nil
    local idx = row and row.slotIndex or nil
    if idx == nil or #self.state.slots <= 1 then return end
    self.state.undo = nil
    table.remove(self.state.slots, idx)
    self.state.countText = tostring(#self.state.slots)
    writeEntry(self.countEntry, self.state.countText)
    self:jumpToSlot(math.min(idx, #self.state.slots), "time")
end

function Modal:onPrevPage()
    if self.state == nil or self.state.page <= 1 then return end
    self.state.page = self.state.page - 1
    self:syncVisibleSlotEntries()
    self:recalc()
    self:layout()
end

function Modal:onNextPage()
    if self.state == nil or self.state.page >= self:totalPages() then return end
    self.state.page = self.state.page + 1
    self:syncVisibleSlotEntries()
    self:recalc()
    self:layout()
end

function Modal:onPagePicked(combo)
    if self.state == nil then return end
    local p = combo:getOptionData(combo.selected)
    if type(p) ~= "number" or p == self.state.page then return end
    self.state.page = p
    self:syncVisibleSlotEntries()
    self:recalc()
    self:layout()
end

function Modal:onGoBad()
    if self.ev == nil or self.ev.badRow <= 0 then return end
    local idx = self.ev.badRow
    local col = (self.ev.rowTimeErr[idx] == nil and self.ev.rowQtyErr[idx] ~= nil) and "qty" or "time"
    self:jumpToSlot(idx, col)
end

function Modal:onRetryClick()
    if self.onRetryCb then self.onRetryCb() end
end

function Modal:onCancelClick()
    self:close(false)
end

function Modal:onApplyClick()
    if not self.canWrite or self.baseMoved or self.phase ~= "edit" then return end
    if not self.page.owner:writeAllowed() then
        self.page:updateEnabled()
        return
    end
    for k = 1, PAGE_SIZE do self:normalizeTimeEntry(self.slotRows[k].timeEntry) end
    self:normalizeTimeEntry(self.randomEntries.start)
    self:normalizeTimeEntry(self.randomEntries.finish)
    self:recalc()
    local ev = self.ev
    if ev == nil or not ev.canApply then
        if ev ~= nil and ev.badRow > 0 then self:onGoBad() end
        return
    end
    local cb = self.onApplyCb
    local result
    if self.kind == "single" then
        result = {
            kind = "single",
            cap = tostring(ev.cap),
            schedule = ev.encoded or "",
        }
    else
        result = {
            kind = "batch",
            mode = self.state.mode,
            times = ev.encoded,
        }
    end
    self.onApplyCb, self.onCancelCb, self.onRetryCb = nil, nil, nil
    self:close(true)
    if cb then cb(result) end
end

function Modal:onEscape()
    if not self:getIsVisible() then return false end
    if self.pageCombo and self.pageCombo.expanded == true then
        closeCombo(self.pageCombo)
        return true
    end
    self:close(false)
    return true
end

function Modal:tick()
    if not self:getIsVisible() or self.phase ~= "edit" then return end
    for _, e in ipairs(self.bodyEntries) do
        if e:getIsVisible() then
            local focused = e.isFocused and e:isFocused() == true
            if e.ecPrevFocused == true and not focused and e.ecCol == "time" then
                self:normalizeTimeEntry(e)
            end
            e.ecPrevFocused = focused
            if e.isEditable and e:isEditable() then
                local v = entryText(e)
                if e.ecSeenText ~= v then
                    e.ecSeenText = v
                    self:onInputChanged(e)
                end
            end
        else
            e.ecPrevFocused = false
        end
    end
end

-- ---------- layout helpers ----------

local function label(body, str, x, cy, w, ...)
    local y = cy - body.scrollOffset
    if y < 0 or y + fontH.small > body.height or w <= 0 then return end
    local token, right = ...
    local texts = body.paint.texts
    texts[#texts + 1] = { text = fit(str, w, nil), x = right and x + w or x, y = y,
        token = token or "text", right = right }
end

local function bar(body, x, cy, w, h, token)
    local y = cy - body.scrollOffset
    if y < 0 or y + h > body.height or w < 1 then return end
    local bars = body.paint.bars
    bars[#bars + 1] = { x = x, y = y, w = w, h = h, token = token }
end

local function placeCtl(body, c, x, cy, w, h, ...)
    local labelY = ...
    local ay = cy - body.scrollOffset
    c.ecFormY, c.ecFormH, c.ecFormLabelY = cy, h, labelY or cy
    if ay >= 0 and ay + h <= body.height then
        c:setVisible(true)
        c:setX(x); c:setY(ay)
        c:setWidth(w); c:setHeight(h)
        if c.fullTitle ~= nil and c.setTitle ~= nil then U.setButtonTitle(c, c.fullTitle, nil) end
        if c._trackW ~= nil then c._trackW = math.max(1, w - 12) end
    end
end

local function wrapped(body, str, x, y, w, token)
    for _, line in ipairs(U.wrapText(str, math.max(40, w), math.huge)) do
        label(body, line, x, y, w, token)
        y = y + lineH()
    end
    return y
end

function Modal:placeHeader(y, w)
    local body, st = self.body, self.state
    local single, eh, ch = self.kind == "single", entryH(), chipH()
    local reset = getText(T .. "Admin_Shop_SchedReset", S.clockForOffset(self.resetMin, 0), S.tzLabel(self.zoneMin))
    local endX
    if single then
        local cap, unit = self:word("Admin_Shop_BuybackCap"), self:word("Admin_Shop_SchedCapUnit")
        local fieldW = math.max(72, tw("1000000") + 18)
        local x = tw(cap) + 8
        label(body, cap, 0, y + 6, x - 8)
        placeCtl(body, self.capEntry, x, y, fieldW, eh)
        x = x + fieldW + 8
        label(body, unit, x, y + 6, w - x, "textMuted")
        endX = x + tw(unit)
    else
        local selected = getText(T .. "Admin_Shop_SchedSelected", tostring(#st.items))
        label(body, selected, 0, y + 6, w)
        endX = tw(selected)
    end
    if endX + 12 + tw(reset) > w then y = y + eh end
    label(body, reset, 0, y + 6, w, "textMuted", true)
    y = y + eh + 8
    if self.baseMoved then y = wrapped(body, tr("Admin_Shop_Changed"), 0, y, w, "warn") end
    if not self.canWrite then y = wrapped(body, tr("Admin_Shop_SchedReadOnly"), 0, y, w, "warn") end
    self.modeKeepButton.fullTitle = self:word("Admin_Shop_SchedKeep")
    self.modeAllButton.fullTitle = self:word(single and "Admin_Shop_SchedAllDay" or "Admin_Shop_SchedClear")
    local modes = {}
    if not single then modes[1] = self.modeKeepButton end
    modes[#modes + 1] = self.modeAllButton
    if not self.restock then modes[#modes + 1] = self.modeCustomButton end
    modes[#modes + 1] = self.modeRandomButton
    local cols = #modes
    for _, b in ipairs(modes) do
        if tw(b.fullTitle) + 16 > math.floor((w + 4) / #modes) - 4 then cols = 2 end
    end
    local step = math.floor((w + 4) / cols)
    for i, b in ipairs(modes) do
        placeCtl(body, b, ((i - 1) % cols) * step, y + math.floor((i - 1) / cols) * (ch + 6), step - 4, ch)
    end
    return y + math.ceil(#modes / cols) * (ch + 6) + 2
end

local RANDOM_ROWS = {
    { "Admin_Shop_RandBatches", "minB", "maxB" },
    { "Admin_Shop_RandQty", "minQ", "maxQ" },
    { "Admin_Shop_RandWindow", "start", "finish" },
    { "Admin_Shop_RandGap", "gap" },
}

-- The rule's seven boxes; a narrow body puts each row's boxes under its label.
function Modal:placeRandom(y, w)
    local body, rv, boxes = self.body, self.ev.rand, self.randomEntries
    local eh, lh = entryH(), lineH()
    y = wrapped(body, self:word("Admin_Shop_RandNote"), 0, y, w, "textMuted") + 4
    local labelW = 0
    for _, row in ipairs(RANDOM_ROWS) do labelW = math.max(labelW, tw(self:word(row[1]))) end
    labelW = math.min(labelW + 12, math.floor(w * 0.4))
    local fieldW = math.max(76, tw("1000000") + 18)
    local to = tr("Admin_Shop_RandTo")
    local stacked = labelW + fieldW * 2 + tw(to) + 16 > w
    for _, row in ipairs(RANDOM_ROWS) do
        local x, labelY = labelW, y
        if stacked then
            label(body, self:word(row[1]), 0, y, w, "textMuted")
            x, y = 0, y + lh
        else
            label(body, self:word(row[1]), 0, y + 6, labelW - 8, "textMuted")
        end
        placeCtl(body, boxes[row[2]], x, y, fieldW, eh, labelY)
        if row[3] then
            label(body, to, x + fieldW + 8, y + 6, tw(to))
            placeCtl(body, boxes[row[3]], x + fieldW + tw(to) + 16, y, fieldW, eh, labelY)
        end
        y = y + eh + 6
    end
    local v = rv.values
    if v.start ~= nil and v.finish ~= nil and v.finish >= v.start then
        y = wrapped(body, getText(T .. "Admin_Shop_RandWindowSpan", S.clockLabel(self.resetMin, v.start),
            S.clockLabel(self.resetMin, v.finish), tostring(v.finish - v.start)), 0, y, w, "textMuted")
    end
    if rv.lo ~= nil then
        y = wrapped(body, getText(T .. self:key("Admin_Shop_RandCapRange"), amountText(rv.lo), amountText(rv.hi)),
            0, y, w, self.ev.capErr ~= nil and "errorText" or "textMuted")
    end
    return y + 8
end

-- The server's table for the stored random rule on its own reward day: every batch, as dealt.
function Modal:placeToday(y, w)
    local body, today = self.body, self.today
    if today == nil then
        if not isRandom(self.state) then return y end
        return wrapped(body, tr("Admin_Shop_RandTodayNone"), 0, y, w, "textMuted") + 8
    end
    if today.missing then return wrapped(body, self:word("Admin_Shop_RandTodayMissing"), 0, y, w, "warn") + 8 end
    local lh, top, x, inner = lineH(), y, PAD, w - PAD * 2
    local openText, waitText = self:word("Admin_Shop_RandOpen"), self:word("Admin_Shop_RandWaiting")
    y = wrapped(body, getText(T .. self:key("Admin_Shop_RandTodayTitle"), today.day), x, y + 6, inner, "accent")
    y = wrapped(body, getText(T .. self:key("Admin_Shop_RandTodayUsed"), amountText(today.used),
        amountText(today.remaining), amountText(today.total)), x, y, inner, "text")
    if self.ev.encoded ~= self.todayStored or self.ev.cap ~= today.total then
        y = wrapped(body, tr("Admin_Shop_RandTodayStored"), x, y, inner, "warn")
    end
    local stateW = math.max(tw(openText), tw(waitText), tw(tr("Admin_Shop_RandColState")))
    local timeX = x + math.floor(inner * 0.12)
    local qtyX = x + math.floor(inner * 0.42)
    local cumX = x + math.floor(inner * 0.62)
    local cumW = x + inner - stateW - 8 - cumX
    label(body, tr("Admin_Shop_SchedLot"), x, y + 4, timeX - x - 6, "textMuted")
    label(body, self:word("Admin_Shop_SchedColTime"), timeX, y + 4, qtyX - timeX - 6, "textMuted")
    label(body, tr("Admin_Shop_SchedColAdd"), qtyX, y + 4, cumX - qtyX - 6, "textMuted")
    label(body, self:word("Admin_Shop_SchedColCum"), cumX, y + 4, cumW, "textMuted")
    label(body, tr("Admin_Shop_RandColState"), x, y + 4, inner, "textMuted", true)
    y = y + lh + 6
    for i, row in ipairs(today.rows) do
        local tok = row.open and "accent" or "text"
        bar(body, x, y, inner, 1, "border")
        label(body, string.format("%02d", i), x, y + 3, timeX - x - 6, tok)
        label(body, S.clockLabel(self.resetMin, row.offset), timeX, y + 3, qtyX - timeX - 6, tok)
        label(body, getText(T .. "Admin_Shop_SchedGain", amountText(row.qty)), qtyX, y + 3, cumX - qtyX - 6, tok)
        label(body, getText(T .. "Card_Lots", amountText(row.cum)), cumX, y + 3, cumW, tok)
        label(body, row.open and openText or waitText, x, y + 3, inner,
            row.open and "accent" or "textMuted", true)
        y = y + lh + 4
    end
    local paintBoxes = body.paint.boxes
    paintBoxes[#paintBoxes + 1] = { x = 0, y = top - body.scrollOffset, w = w, h = y + 6 - top }
    return y + 14
end

function Modal:placeShortcuts(y, w)
    local body, ch, eh = self.body, chipH(), entryH()
    local quick = tr("Admin_Shop_SchedQuick")
    local count = tr("Admin_Shop_SchedSplitLabel")
    local countW = math.max(52, tw("1440") + 18)
    local splitW = tw(self.splitButton.fullTitle) + 24
    local manualW = tw(count) + countW + splitW + 12
    local quickW = tw(quick) + 8
    for _, b in ipairs(self.quickButtons) do quickW = quickW + tw(b.fullTitle) + 24 end
    local undoW = tw(self.undoButton.fullTitle) + 20
    local x = tw(quick) + 8
    if quickW + undoW > w then
        label(body, quick, 0, y, w, "textMuted")
        y, x = y + lineH(), 0
    else
        label(body, quick, 0, y + 4, x - 8, "textMuted")
    end
    local maxW = math.floor((w - x - undoW) / 3) - 6
    for _, b in ipairs(self.quickButtons) do
        local bw = math.min(maxW, tw(b.fullTitle) + 18)
        placeCtl(body, b, x, y, bw, ch)
        x = x + bw + 6
    end
    placeCtl(body, self.undoButton, x, y, undoW, ch)
    if x + undoW + 10 + manualW > w then y = y + ch + 6 end
    x = w - splitW - countW - 6
    label(body, count, 0, y + 6, x - 6, "textMuted", true)
    placeCtl(body, self.countEntry, x, y, countW, eh)
    placeCtl(body, self.splitButton, w - splitW, y, splitW, eh)
    return y + eh + 8
end

-- Time is proportional to minutes since reset. Omit labels that would collide on short intervals.
function Modal:placeTimeline(x, y, w)
    local body, st, ev = self.body, self.state, self.ev
    local lh, n = lineH(), #st.slots
    local markY = y + lh
    local finish = S.clockLabel(self.resetMin, DAY - 1)
    local limit = x + w - tw(finish) - 6
    local first = S.clockForOffset(self.resetMin, 0)
    label(body, first, x, markY, w, "textMuted")
    label(body, finish, x, markY, w, "textMuted", true)
    local last = x + tw(first) + 6
    if st.multi and ev.canApply then
        local lo, hi = 1, n
        if n > 64 then
            lo = ev.current or 1
            hi = math.min(n, lo + 1)
        end
        for i = lo, hi do
            local off = ev.rowOffset[i]
            local left = x + math.floor(off * w / DAY)
            local right = x + math.floor((ev.rowOffset[i + 1] or DAY) * w / DAY)
            local span = right - left
            if span >= 3 then
                local active = i == ev.current
                local gain = getText(T .. "Admin_Shop_SchedGain", amountText(ev.rowCum[i] - (ev.rowCum[i - 1] or 0)))
                local gw = tw(gain)
                if gw + 4 <= span then
                    label(body, gain, left + math.floor((span - gw) / 2), y, gw, active and "accent" or "text")
                end
                bar(body, left, markY - 4, span - 2, 3, off <= ev.at and "accent" or "border")
            end
            if left >= last then
                local when = S.clockLabel(self.resetMin, off)
                local endX = left + tw(when)
                if endX < limit then
                    label(body, when, left, markY, tw(when), "textMuted")
                    last = endX + 6
                end
            end
        end
    end
    if self.simSlider then
        local sh = self.simSlider.height
        placeCtl(body, self.simSlider, x - 6, markY + lh, w + 12, sh, y)
        return markY + lh + sh
    end
    return markY + lh
end

function Modal:placeTrial(y, w)
    local body, ev = self.body, self.ev
    local top, x = y, PAD
    local inner, eh = w - PAD * 2, entryH()
    y = self:placeTimeline(x, y + 6, inner)
    local title = getText(T .. "Admin_Shop_SchedSimTitle", S.clockLabel(self.resetMin, ev.at))
    local used = tr("Admin_Shop_SchedSimUsed")
    local boxW = math.max(64, tw("1000000") + 16)
    local fieldX = x + tw(title) + tw(used) + 20
    label(body, title, x, y + 6, tw(title), "accent")
    label(body, used, x + tw(title) + 12, y + 6, tw(used), "textMuted")
    placeCtl(body, self.usedEntry, fieldX, y, boxW, eh)
    local tx = fieldX + boxW + 12
    if tx + tw(ev.simMain) > x + inner then
        y = wrapped(body, ev.simMain, x, y + eh + 4, inner, ev.simToken)
        if ev.simSub ~= "" then y = wrapped(body, ev.simSub, x, y, inner, "text") end
    else
        label(body, ev.simMain, tx, y + 6, x + inner - tx, ev.simToken)
        if tx + tw(ev.simMain) + 12 + tw(ev.simSub) > x + inner then
            y = wrapped(body, ev.simSub, x, y + eh + 4, inner, "text")
        else
            label(body, ev.simSub, x, y + 6, inner, "text", true)
            y = y + eh
        end
    end
    local boxes = body.paint.boxes
    boxes[#boxes + 1] = { x = 0, y = top - body.scrollOffset, w = w, h = y + 6 - top }
    return y + 14
end

function Modal:placeSlots(y, w)
    local body, st, ev = self.body, self.state, self.ev
    local eh, ch, lh = entryH(), chipH(), lineH()
    if self:totalPages() > 1 then
        local pw = math.min(tw(self.prevPageButton.fullTitle) + 18, math.floor(w * 0.28))
        local nw = math.min(tw(self.nextPageButton.fullTitle) + 18, math.floor(w * 0.28))
        placeCtl(body, self.prevPageButton, 0, y, pw, ch)
        placeCtl(body, self.pageCombo, pw + 6, y, w - pw - nw - 12, eh)
        placeCtl(body, self.nextPageButton, w - nw, y, nw, ch)
        y = y + eh + 6
    end
    local single = self.kind == "single"
    local remW = math.min(math.floor(w / 4), math.max(60, tw(tr("Wanted_RemoveOption")) + 20))
    local timeX = math.floor(w * 0.14)
    local qtyX = math.floor(w * 0.39)
    local cumX = math.floor(w * 0.65)
    local numW = math.max(76, tw("1000000") + 18)
    local timeW = math.max(76, tw("00:00") + 22)
    label(body, tr("Admin_Shop_SchedLot"), 8, y, timeX - 12, "textMuted")
    label(body, tr("Admin_Shop_SchedColTime"), timeX, y, qtyX - timeX - 6, "textMuted")
    if single then
        label(body, tr("Admin_Shop_SchedColAdd"), qtyX, y, cumX - qtyX - 6, "textMuted")
        label(body, tr("Admin_Shop_SchedColCum"), cumX, y, w - remW - cumX - 6, "textMuted")
    end
    y = y + lh
    for _, row in ipairs(self.slotRows) do
        local i = row.slotIndex
        if i then
            if ev.rowNextDay[i] and (i == self.slotRows[1].slotIndex or not ev.rowNextDay[i - 1]) then
                y = wrapped(body, S.clockLabel(self.resetMin, ev.rowOffset[i]), timeX, y, w - timeX, "accent")
            end
            local active = ev.canApply and i == ev.current
            bar(body, 0, y, w, 1, "border")
            if active then
                bar(body, 0, y + 1, w, eh + 5, "surfaceTitle")
                bar(body, 0, y + 1, 3, eh + 5, "accent")
            end
            label(body, string.format("%02d", i), 8, y + 9, timeX - 12, active and "accent" or "text")
            placeCtl(body, row.timeEntry, timeX, y + 3, timeW, eh)
            if single then
                placeCtl(body, row.qtyEntry, qtyX, y + 3, numW, eh)
                local total = ev.rowCum[i] and getText(T .. "Card_Lots", amountText(ev.rowCum[i])) or "-"
                label(body, total, cumX, y + 9, w - remW - cumX - 6, active and "accent" or "text")
            end
            placeCtl(body, row.removeButton, w - remW, y + 4, remW, ch)
            y = y + eh + 6
        end
    end
    bar(body, 0, y, w, 1, "border")
    return y + 6
end

-- For a long day or a narrow viewport, keep the paged time editor and show the exact
-- per-item split as a quotient and remainder, never a clipped subset of the products.
function Modal:placeBatch(y, w)
    local body, ev, st = self.body, self.ev, self.state
    local n, lh = #st.slots, lineH()
    local custom = st.mode == "custom"
    local cell = math.max(84, tw("1000000") + 16, tw(tr("Wanted_RemoveOption")) + 16)
    local daily = math.max(tw(tr("Admin_Shop_SchedDaily")), tw("1,000,000")) + 16
    local result = math.max(tw(tr("Admin_Shop_SchedResult")), tw("1,000,000 / 1,000,000")) + 12
    local hasMidnight = n > 0 and ev.rowNextDay[n]
    if hasMidnight then cell = math.max(cell, tw(S.clockLabel(self.resetMin, ev.rowOffset[n])) + 8) end
    local matrix = custom and n > 0 and n <= PAGE_SIZE and ev.countNum == n
        and w >= n * cell + daily + result + 120
    self.matrix = matrix
    if custom and not matrix then y = self:placeSlots(y, w) end
    local nameW = matrix and math.floor((w - daily - result) / (n + 1)) or math.floor(w * 0.32)
    if matrix then nameW = math.max(120, math.min(nameW, w - daily - result - n * cell)) end
    local start = nameW + daily
    local step = matrix and math.floor((w - start - result) / n) or 0
    local headY = y
    if matrix and hasMidnight then y = y + lh end
    label(body, tr("Shop_Col_Item"), 8, y + 6, nameW - 12, "textMuted")
    if matrix then
        label(body, tr("Admin_Shop_SchedDaily"), nameW, y + 6, daily - 8, "textMuted", true)
        for i = 1, n do
            local row = self.slotRows[i]
            local x = start + (i - 1) * step
            local off = math.floor((step - cell) / 2)
            if ev.rowNextDay[i] then
                label(body, S.clockLabel(self.resetMin, ev.rowOffset[i]), x + off, headY, cell, "accent")
            end
            placeCtl(body, row.timeEntry, x + off, y, cell - 4, entryH(), headY)
            placeCtl(body, row.removeButton, x + off, y + entryH() + 3, cell - 4, chipH())
        end
    end
    label(body, tr(custom and "Admin_Shop_SchedResult" or "Admin_Shop_SchedDaily"),
        nameW, y + 6, w - nameW - 8, "textMuted", true)
    y = y + entryH() + 4 + (matrix and chipH() + 3 or 0)
    local rh = lh + 6
    if not matrix then
        for _, item in ipairs(ev.itemRows) do
            bar(body, 0, y, w, 1, "border")
            label(body, item.name, 8, y + 5, nameW - 12, item.status == "ok" and "text" or "errorText")
            local noteW = w - nameW - 8
            if tw(item.note) <= noteW then
                label(body, item.note, nameW, y + 5, noteW, item.token, true)
                y = y + rh
            else
                y = wrapped(body, item.note, nameW, y + 5, noteW, item.token) + 1
            end
        end
        return y + 8
    end
    local first = math.max(1, math.floor((body.scrollOffset - y) / rh) + 1)
    local last = math.min(#ev.itemRows, math.ceil((body.scrollOffset + body.height - y) / rh))
    for j = first, last do
        local item = ev.itemRows[j]
        local ty = y + (j - 1) * rh
        local bad = item.status ~= "ok"
        bar(body, 0, ty, w, 1, "border")
        if bad then bar(body, 0, ty + 1, w, rh - 1, "errorSurface") end
        label(body, item.name, 8, ty + 5, nameW - 12, bad and "errorText" or "text")
        local cap = amountText(item.cap)
        label(body, cap, nameW, ty + 5, daily - 8, item.token, true)
        for i = 1, n do
            local value = bad and "-" or amountText(api.share(item.cap, n, i))
            local x = start + (i - 1) * step + math.floor((step - tw(value)) / 2)
            label(body, value, x, ty + 5, step, item.token)
        end
        label(body, bad and item.note or cap .. " / " .. cap, w - result, ty + 5, result - 8, item.token, true)
    end
    y = y + #ev.itemRows * rh
    bar(body, 0, y, w, 1, "border")
    return y + 8
end

function Modal:placeStatus(y, w)
    local st, ev, body = self.state, self.ev, self.body
    local msg, token, action = ev.problem, "errorText", nil
    if ev.fixCount then
        action = self.fixButton
        action.fullTitle = getText(T .. "Admin_Shop_SchedFixCount", tostring(ev.fixCount))
    elseif ev.badRow > 0 and math.ceil(ev.badRow / PAGE_SIZE) ~= st.page then
        action = self.goBadButton
    elseif not msg and st.mode == "custom" and st.undo and st.undo.fixing then
        msg = getText(T .. "Admin_Shop_SchedGroupChanged", tostring(#st.items), tostring(#st.slots))
        token = "accent"
    end
    if not msg then return y end
    local bw = action and math.min(math.floor(w * 0.42), tw(action.fullTitle) + 24) or 0
    local top = y
    y = wrapped(body, msg, 8, y + 6, w - bw - 24, token)
    if action then
        placeCtl(body, action, w - bw - 6, top + 4, bw, chipH())
        y = math.max(y, top + chipH())
    end
    bar(body, 0, top, w, y + 8 - top, token == "errorText" and "errorSurface" or "surfaceTitle")
    return y + 14
end

function Modal:placeEditor(w)
    local y = self:placeEditorBody(w)
    if self.kind == "single" then y = self:placeToday(y, w) end
    return y
end

function Modal:placeEditorBody(w)
    local body, ev, st = self.body, self.ev, self.state
    local y = self:placeHeader(0, w)
    local custom, single = isCustom(st), self.kind == "single"
    if custom then y = self:placeShortcuts(y, w) end
    if ev.problem or (custom and not single) then y = self:placeStatus(y, w) end
    if isRandom(st) then
        y = self:placeRandom(y, w)
        return single and y or self:placeBatch(y, w)
    end
    if single and self.restock then
        -- the whole limit at reset: there is no timeline to try out
        y = wrapped(body, tr("Admin_Shop_RestockOnceNote"), 0, y, w, "textMuted") + 8
    elseif single then
        y = self:placeTrial(y, w)
        if custom then y = self:placeSlots(y, w) end
    else
        if not custom then
            local note = st.mode == "keep" and "Admin_Shop_SchedBatchKeepNote" or "Admin_Shop_SchedBatchClearNote"
            y = wrapped(body, self:word(note), 0, y, w, "textMuted")
        end
        y = self:placeBatch(y, w)
    end
    if not custom then return y end
    local addW = math.min(tw(self.addRowButton.fullTitle) + 24, math.floor(w * 0.45))
    placeCtl(body, self.addRowButton, 0, y, addW, chipH())
    local left, summary = addW + 8, nil
    if single then
        local eqW = math.min(tw(self.equalButton.fullTitle) + 24, math.floor(w * 0.45))
        placeCtl(body, self.equalButton, left, y, eqW, chipH())
        left = left + eqW + 8
        if ev.sum then
            summary = getText(T .. "Admin_Shop_SchedTotal", tostring(#st.slots), amountText(ev.sum), amountText(ev.cap))
        end
    elseif ev.canApply then
        summary = getText(T .. "Admin_Shop_SchedBatchOk", tostring(#st.slots))
    end
    if summary and tw(summary) > w - left then
        return wrapped(body, summary, 0, y + chipH() + 6, w, "textMuted")
    end
    if summary then label(body, summary, left, y + 4, w - left, "textMuted", true) end
    return y + chipH() + 4
end

function Modal:placeBody(preserveFocus)
    local body = self.body
    local focused = nil
    for _, c in ipairs(self.bodyControls) do
        if preserveFocus and c.isFocused and c:isFocused() then focused = c end
        c:setVisible(false)
        c.ecFormY, c.ecFormH, c.ecFormLabelY = nil, nil, nil
    end
    body.paint = { boxes = {}, bars = {}, texts = {} }
    if not self:getIsVisible() then
        body.contentH = 0
        self:unfocusInputs()
        return
    end
    local w, h = math.max(120, body.width - 20), body.height
    if self.phase == "loading" or self.phase == "error" then
        local tok = self.phase == "error" and "errorText" or "textMuted"
        body.contentH = wrapped(body, self.loadMessage or "", 0, PAD, w, tok) + PAD
        body.vscroll:setVisible(body.contentH > h)
        self:unfocusInputs()
        return
    end
    if self.state == nil or self.ev == nil then return end
    body.contentH = self:placeEditor(w)
    body.vscroll:setX(body.width - 17)
    body.vscroll:setY(0)
    body.vscroll:setWidth(17)
    body.vscroll:setHeight(h)
    body.vscroll:setVisible(body.contentH > h)
    local maxOff = body:maxScrollOffset()
    if (body.scrollOffset or 0) > maxOff then
        body.scrollOffset = maxOff
        return self:placeBody(preserveFocus)
    end
    if focused then body:scrollTo(focused) end
    for _, c in ipairs(self.bodyControls) do
        if not c:getIsVisible() then
            if c.unfocus then pcall(c.unfocus, c) end
            if c == self.pageCombo then closeCombo(c) end
            if c == self.simSlider then releaseSlider(c) end
        end
    end
end

function Modal:layout()
    local w, h = self.width, self.height
    local ch = chipH()
    local titleH = math.max(CARD_TITLE_H, fontH.medium + 12)
    local footH = ch + PAD * 2
    local g = { titleH = titleH, footY = h - footH }
    self.g = g

    self.closeButton:setVisible(true)
    self.closeButton:setWidth(ch); self.closeButton:setHeight(ch)
    self.closeButton:setX(w - PAD - ch)
    self.closeButton:setY(math.floor((titleH - ch) / 2))

    local titleStr = self:word(self.kind == "batch" and "Admin_Shop_SchedTitleBatch" or "Admin_Shop_Sched")
    if self.kind == "single" and self.phase == "edit" then
        titleStr = titleStr .. "  -  " .. self.itemName .. "  " .. self.qtyText
    end
    g.titleText = fit(titleStr, math.max(40, self.closeButton.x - PAD * 2), UIFont.Medium)
    g.titleY = math.floor((titleH - fontH.medium) / 2)

    local btnY = h - PAD - ch
    local showApply = self.phase == "edit"
    local showRetry = self.phase == "error" and not self.loadStale and self.onRetryCb ~= nil
    self.applyButton:setVisible(showApply)
    self.retryButton:setVisible(showRetry)
    self.cancelButton:setVisible(true)

    local rightBtns = {}
    if showRetry then rightBtns[#rightBtns + 1] = self.retryButton end
    rightBtns[#rightBtns + 1] = self.cancelButton
    if showApply then rightBtns[#rightBtns + 1] = self.applyButton end
    local maxBtnW = math.floor((w - PAD * 2 - 6 * (#rightBtns - 1)) / math.max(1, #rightBtns))
    local rx = w - PAD
    for i = #rightBtns, 1, -1 do
        local b = rightBtns[i]
        local bw = math.min(tw(b.fullTitle) + 24, maxBtnW)
        b:setWidth(bw); b:setHeight(ch)
        rx = rx - bw
        b:setX(rx); b:setY(btnY)
        U.setButtonTitle(b, b.fullTitle, nil)
        rx = rx - 6
    end

    if showApply and rx - PAD > 100 then
        g.stage = fit(tr("Admin_Shop_SchedStage"), rx - PAD, nil)
        g.stageY = btnY + math.floor((ch - fontH.small) / 2)
    end
    local bodyY = titleH + PAD
    local bodyH = math.max(40, g.footY - bodyY)
    local bodyW = math.max(80, math.min(w - PAD * 2, 960))
    self.body:setX(math.floor((w - bodyW) / 2)); self.body:setY(bodyY)
    self.body:setWidth(bodyW)
    self.body:setHeight(bodyH)
    self:applyVisualStates()
    self:placeBody(false)
end

function Modal:resize(width, height)
    if self.width ~= width then self:setWidth(width) end
    if self.height ~= height then self:setHeight(height) end
    if self:getIsVisible() then self:layout() end
end

-- ---------- keyboard & controller targets ----------

function Modal:keyboardTargets()
    if not self:getIsVisible() then return {} end
    local out = {}
    local body, title = self.body, self:word("Admin_Shop_Sched")
    local function add(kind, label, control, inBody)
        if control == nil then return end
        if inBody and control.ecFormY == nil then return end
        out[#out + 1] = { kind = kind, label = label, control = control, scrollOwner = inBody and body or nil }
    end
    local function group(label, buttons, inBody)
        local shown = {}
        for _, b in ipairs(buttons) do
            if b ~= nil and ((inBody and b.ecFormY ~= nil)
                or (not inBody and b:getIsVisible())) then
                shown[#shown + 1] = b
            end
        end
        if #shown > 0 then
            out[#out + 1] = { kind = "group", label = label, controls = shown, scrollOwner = inBody and body or nil }
        end
    end
    if self.phase ~= "edit" then
        local btns = {}
        if self.retryButton:getIsVisible() then btns[#btns + 1] = self.retryButton end
        btns[#btns + 1] = self.cancelButton
        btns[#btns + 1] = self.closeButton
        group(title, btns, false)
        return out
    end
    if body:maxScrollOffset() > 0 then
        out[#out + 1] = { kind = "scroll", label = title, control = body, focusable = false }
    end
    if self.kind == "single" then
        add("entry", self:word("Admin_Shop_BuybackCap"), self.capEntry, true)
        group(title, { self.modeAllButton, self.modeCustomButton, self.modeRandomButton }, true)
    else
        group(title,
            { self.modeKeepButton, self.modeAllButton, self.modeCustomButton, self.modeRandomButton }, true)
    end
    local random = isRandom(self.state)
    if random then
        for _, row in ipairs(RANDOM_ROWS) do
            local name = self:word(row[1])
            if row[3] == nil then
                add("entry", name, self.randomEntries[row[2]], true)
            else
                local time = row[2] == "start"
                add("entry", getText(T .. (time and "Admin_Shop_RandStart" or "Admin_Shop_RandLow"), name),
                    self.randomEntries[row[2]], true)
                add("entry", getText(T .. (time and "Admin_Shop_RandEnd" or "Admin_Shop_RandHigh"), name),
                    self.randomEntries[row[3]], true)
            end
        end
    end
    local custom = isCustom(self.state)
    if custom then
        group(tr("Admin_Shop_SchedQuick"), self.quickButtons, true)
        add("button", self.undoButton.fullTitle, self.undoButton, true)
        add("entry", tr("Admin_Shop_SchedSplitLabel"), self.countEntry, true)
        add("button", self.splitButton.fullTitle, self.splitButton, true)
        add("button", self.fixButton.fullTitle, self.fixButton, true)
        add("button", self.goBadButton.fullTitle, self.goBadButton, true)
    end
    if self.kind == "single" and not random then
        if self.simSlider then add("button", tr("Admin_Shop_SchedSliderLabel"), self.simSlider, true) end
        add("entry", tr("Admin_Shop_SchedSimUsed"), self.usedEntry, true)
    end
    if custom then
        if self:totalPages() > 1 then
            add("button", self.prevPageButton.fullTitle, self.prevPageButton, true)
            add("combo", title, self.pageCombo, true)
            add("button", self.nextPageButton.fullTitle, self.nextPageButton, true)
        end
        for k = 1, PAGE_SIZE do
            local row = self.slotRows[k]
            if row.slotIndex ~= nil then
                add("entry", tr("Admin_Shop_SchedColTime"), row.timeEntry, true)
                if self.kind == "single" then add("entry", tr("Admin_Shop_SchedColAdd"), row.qtyEntry, true) end
                add("button", row.removeButton.fullTitle, row.removeButton, true)
            end
        end
        group(title, { self.addRowButton, self.equalButton }, true)
    end
    group(title, { self.cancelButton, self.applyButton, self.closeButton }, false)
    return out
end

-- ---------- painting & mouse barrier ----------

function Modal:prerender()
    local g = self.g
    if not g then return end
    local w, h = self.width, self.height
    local surf = U.color("surface")
    local titleBg = U.color("surfaceTitle")
    local br = U.color("border")
    -- Opaque backdrop so the underlying shop editor never bleeds through.
    self:drawRect(0, 0, w, h, 1, surf.r, surf.g, surf.b)
    self:drawRect(0, 0, w, g.titleH, titleBg.a, titleBg.r, titleBg.g, titleBg.b)
    self:drawRect(0, g.titleH - 1, w, 1, br.a, br.r, br.g, br.b)
    self:drawRect(0, g.footY, w, 1, br.a, br.r, br.g, br.b)
    U.border(self, 0, 0, w, h, "border", nil)
    text(self, g.titleText, PAD, g.titleY, "text", UIFont.Medium)
    if g.stage and self.canWrite and not self.baseMoved then
        text(self, g.stage, PAD, g.stageY, "textMuted")
    end
end

function Modal:render() end
function Modal:onMouseDown() return true end
function Modal:onMouseUp() return true end
function Modal:onRightMouseDown() return true end
function Modal:onRightMouseUp() return true end
function Modal:onMouseMove() return true end
function Modal:onMouseWheel() return true end

-- ---------- constructor ----------

function S.create(page)
    local o = ISPanel:new(0, 0, 400, 300)
    setmetatable(o, Modal)
    o.background = false
    o.page = page
    o.phase = "closed"
    o.kind = "single"
    o.resetMin = 0
    o.zoneMin = 0
    o.canWrite = false
    o.baseMoved = false
    o.lastPages = -1
    o.lastLen = -1
    o:initialise()
    o:instantiate()
    ISPanel.setVisible(o, false)
    return o
end

return S
