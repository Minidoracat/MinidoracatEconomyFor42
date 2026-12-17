-- Buyback times are minutes from reward-day reset, not the host's wall clock.
if not MinidoracatEconomy then require "MinidoracatEconomy/ECCore" end
local B = {}
MinidoracatEconomy.BuybackSchedule = B

function B.time(minute)
    return string.format("%02d:%02d", math.floor(minute / 60) % 24, minute % 60)
end

function B.parseTime(text)
    if type(text) ~= "string" then return nil end
    local h, m = string.match(text, "^([0-9]?[0-9]):?([0-9][0-9])$")
    if not h or tonumber(h) >= 24 or tonumber(m) >= 60 then return nil end
    return tonumber(h) * 60 + tonumber(m)
end

function B.share(cap, n, i)
    return math.floor(cap / n) + (i <= cap % n and 1 or 0)
end

-- One strict grammar for the persisted "minute:lots,..." and the batch patch "minute,...".
-- Never skip a malformed token: dropping a row changes when the shop may pay for those lots.
local function decode(text, cap)
    if type(text) ~= "string" or text == "" or #text > (cap and 13 or 5) * 1440 then return nil end
    local minutes, totals = {}, cap and {} or nil
    local pos, last, total = 1, -1, 0
    while true do
        local comma = string.find(text, ",", pos, true)
        local token = string.sub(text, pos, comma and comma - 1 or #text)
        local stamp, amount
        if cap then stamp, amount = string.match(token, "^([0-9]+):([0-9]+)$")
        else stamp = string.match(token, "^[0-9]+$") end
        if not stamp or #stamp > 4 then return nil end
        local minute = tonumber(stamp)
        if minute <= last or minute >= 1440 then return nil end
        minutes[#minutes + 1], last = minute, minute
        if cap then
            if #amount > 7 or tonumber(amount) < 1 then return nil end
            total = total + tonumber(amount)
            if total > cap then return nil end
            totals[#minutes] = total
        end
        if not comma then break end
        pos = comma + 1
    end
    if cap and total ~= cap then return nil end
    return minutes, totals
end

function B.parse(text, cap)
    if type(cap) ~= "number" or cap < 1 then return nil end
    local minutes, totals = decode(text, cap)
    if not minutes then return nil end
    return { minutes = minutes, totals = totals }
end

function B.times(text)
    return decode(text, nil)
end

function B.distribute(minutes, cap)
    local n = #minutes
    if n > cap then return nil end
    local parts = {}
    for i, minute in ipairs(minutes) do parts[i] = minute .. ":" .. B.share(cap, n, i) end
    return table.concat(parts, ",")
end

-- Unlike a fixed timetable, every random SKU needs its own roll at reset.
B.RANDOM_MAX = 48
B.RANDOM_MORE, B.RANDOM_LAST = -1, -2

function B.isRandom(bs)
    return bs == B.RANDOM_MORE or bs == B.RANDOM_LAST
end

-- Both ends are inclusive offsets from the reward-day reset. Every batch count in the
-- advertised range must be possible, including on each individual SKU of a batch edit.
function B.random(text, ...)
    local cap = ...
    if type(text) ~= "string" or #text > 38 or string.find(text, ":0%d") then return nil, "range" end
    local a, b, c, d, e, f, g = string.match(text, "^R:(%d+):(%d+):(%d+):(%d+):(%d+):(%d+):(%d+)$")
    if not a then return nil, "range" end
    local lo, hi, small, large = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    local start, finish, gap = tonumber(e), tonumber(f), tonumber(g)
    if lo < 1 or hi < lo or hi > B.RANDOM_MAX or small < 1 or large < small or large > 1000000
        or start > finish or finish >= 1440 or gap < 1 or gap >= 1440 then return nil, "range" end
    if (hi - 1) * gap > finish - start then return nil, "gap" end
    local minCap, maxCap = hi * small, math.min(1000000, lo * large)
    if minCap > maxCap then return nil, "range" end
    if cap ~= nil and (type(cap) ~= "number" or cap ~= math.floor(cap)
        or cap < minCap or cap > maxCap) then return nil, "cap" end
    return { minB = lo, maxB = hi, minQ = small, maxQ = large, start = start, finish = finish, gap = gap,
        minCap = minCap, maxCap = maxCap }
end

-- Reserve the mandatory gaps before drawing the free minutes. At each split leave
-- enough for every remaining lot bound, then shuffle so the last batch isn't special.
local function earlier(a, b) return a < b end
function B.roll(rule, cap, draw)
    local n = rule.minB + draw(rule.maxB - rule.minB + 1)
    local slack = rule.finish - rule.start - (n - 1) * rule.gap
    local times, totals, left = {}, {}, cap
    for i = 1, n do
        times[i] = draw(slack + 1)
        local low = math.max(rule.minQ, left - (n - i) * rule.maxQ)
        local high = math.min(rule.maxQ, left - (n - i) * rule.minQ)
        local qty = low + draw(high - low + 1)
        left = left - qty
        local j = 1 + draw(i)
        totals[i] = totals[j]
        totals[j] = qty
    end
    MinidoracatEconomy.sortSafe(times, earlier)
    local total = 0
    for i = 1, n do
        times[i] = rule.start + times[i] + (i - 1) * rule.gap
        total = total + totals[i]
        totals[i] = total
    end
    return { minutes = times, totals = totals }
end

-- One exact number per row keeps even a 1,000-item list bounded. Two days of minutes,
-- up to 1,000,000 lots, at most 1,440 releases: the product is well below 2^53.
local LOT_RADIX = 1000001
function B.summary(count, minute, lots, nextDay)
    return (count * 2880 + minute % 1440 + (nextDay and 1440 or 0)) * LOT_RADIX + lots
end

function B.next(bs)
    if type(bs) ~= "number" or bs < 0 then return nil end
    local stamp = math.floor(bs / LOT_RADIX)
    return math.floor(stamp / 2880), B.time(stamp), bs % LOT_RADIX, stamp % 2880 >= 1440
end

return B
