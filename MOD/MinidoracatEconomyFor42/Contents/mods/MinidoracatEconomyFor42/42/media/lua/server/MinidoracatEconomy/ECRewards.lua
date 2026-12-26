-- MinidoracatEconomyFor42 — rewards (server authority, spec section 8.2, decisions 2026-09-06).
--
--   Daily check-in: up to CheckinDailyLimit claims per account per *server reward day* (real-world
--   clock; the day flips at RewardDayResetHour in the RewardTimezoneUTC zone, default Taiwan
--   (UTC+8) 00:00), CheckinAmount each or the per-claim CheckinAmountSteps (R.amountFor). The first
--   claim of a day needs CheckinMinPlaytimeMinutes of connected time; claim N >= 2 needs
--   (N - 1) * CheckinIntervalMinutes, never less than the
--   first threshold. Both use today's total connected time, so late collection does not postpone
--   later rewards. Nothing carries into another reward day. No server-wide cap by default (fuse only).
--   Connected time is real time spent online on this server: it stops at logout, continues on the
--   next login of the same day, survives death / a new character (the account keeps its count),
--   and a reward-day flip only keeps the part of an interval that falls into the new day.
--   Survival milestones: once per account per season, granted automatically when the *season's*
--   current life crosses a threshold. The hours come from ECSeasons (S.Seasons.observe, a
--   server-side observation of this very session), never from the character's lifetime
--   getHoursSurvived(): a character that survived 40 days before this season started is at day 0
--   in it, and an observation the season module cannot confirm pays nothing at all.
--   Login streak: consecutive reward days on which the account reached the first claim's
--   threshold, a record shown to the player that pays nothing (section "login streak").
--
-- Engine facts: OnTickEvenPaused keeps firing on an empty PauseEmpty server (IngameState.java:1317);
-- getOnlinePlayers() is the server-side player list (LuaManager.java:4437-4443).

if not MinidoracatEconomy or not MinidoracatEconomy.Config then
    require "MinidoracatEconomy/ECConfig"
end
if not MinidoracatEconomy or not MinidoracatEconomy.Seasons then
    require "MinidoracatEconomy/ECSeasons"
end
local EC = MinidoracatEconomy
local S = EC and EC.Server
local L = EC and EC.Ledger
local X = EC and EC.Export
local Se = EC and EC.Seasons
if not S or not S.AUTHORITY or not L or not X or not Se then
    return
end

EC.Rewards = EC.Rewards or {}
local R = EC.Rewards

R.TICK_MS = 60000                 -- connected-time flush / milestone scan interval
R.CURRENCY = "survivor"
R.MINT_ACCOUNT = "SYSTEM_MINT"
R.MAX_MILESTONES = 16
R.ROLLUP_VERSION = 2

local Cfg = EC.Config
local md = nil
local lastTick = 0
local upOn = false                -- the daily reward was on at the last reward tick
local sessions, countedUntil = {}, {} -- object observations, then the shared wallet watermark
-- IsoPlayer -> what the last rewards.state that object was sent said: { canClaim, day, claimed, counted },
-- or false for an error. nil: it is owed one (never told, a claim reply since, or left). Per
-- object, not per account: two logins can share the same wallet.
local told = {}
-- Numbers every reward snapshot this server process sends (rewards.state and the claim reply) and
-- the refusal notice (ECIdentity, which drops the snapshot shown). The packets are reliable but
-- unordered (PacketTypes ClientCommand), so the client keeps the newest one by this number. Never
-- reset: a client starts over at 0 on each login.
local pushSeq = 0
local function stamp(t)
    pushSeq = pushSeq + 1
    t.seq = pushSeq
    return t
end
R.stamp = stamp

-- ---------- reward day ----------

-- Reward day boundary = RewardDayResetHour in the players' timezone (RewardTimezoneUTC, offset
-- hours from UTC). Deliberately not the host clock: Kahlua's os.date is fixed UTC (pitfalls.md) and a
-- dedicated host is often set to UTC, which would silently move the boundary. The day key is the
-- *local* calendar date of the reward day, so "20260907" reads as the players see it.
function R.resetShiftMs()
    local hour = EC.sandbox("RewardDayResetHour", 0)
    if hour < 0 or hour > 23 then hour = 0 end
    local tz = EC.sandbox("RewardTimezoneUTC", 8)
    if tz < -12 or tz > 14 then tz = 8 end
    local offsetMin = math.floor(tz * 60 + 0.5)   -- 5.5 -> 330; sandbox doubles carry float noise
    return (hour * 60 - offsetMin) * 60000
end

-- A list asks for the same instant's key once per row, so the last answer is kept.
local keyAt, keyOf
function R.dayKey(ms)
    local at = ms - R.resetShiftMs()
    if at ~= keyAt then keyAt, keyOf = at, EC.dayKey(at) end
    return keyOf
end

function R.nextResetMs(ms)
    local shift = R.resetShiftMs()
    local startOfDay = math.floor((ms - shift) / 86400000) * 86400000
    return startOfDay + 86400000 + shift
end

function R.dayStartMs(ms)
    return R.nextResetMs(ms) - 86400000
end

-- ---------- state ----------

function R.init(root)
    md = root
    md.claims = md.claims or {}
    md.rollups = md.rollups or {}
    md.upDays = md.upDays or {}
    lastTick, upOn = 0, false
    sessions, countedUntil = {}, {}
    told = {}
end

-- The season every claim record and every milestone ledger key is scoped by. ECSeasons owns it
-- (md.config.season stays the canonical current id, written there and nowhere else); this file
-- only reads it, and a read taken before the season module is ready has no season rather than an
-- invented one - a made-up id would scope a milestone payment to a season that never existed.
local function seasonId()
    local id = Se.currentId()
    if type(id) ~= "string" or id == "" then return nil end
    return id
end

-- Survival failures are explicit and independent of the daily reward state.
local function progressOf(username)
    local ok, progress, err = pcall(Se.progress, username)
    if ok and type(progress) == "table" then return progress end
    local code = ok and (err or "data_unreadable") or "data_unreadable"
    EC.log("survival progress failed for " .. tostring(username) .. ": " .. tostring(ok and code or progress))
    return nil, code
end

local function observeSurvival(player, ms)
    local ok, hours, err = pcall(Se.observe, player, ms)
    if ok and (hours ~= nil or err == "not_alive") then return hours end
    local code = ok and (err or "data_unreadable") or "data_unreadable"
    EC.log("survival observation failed for " .. S.claimedName(player)
        .. ": " .. tostring(ok and code or hours))
    return nil, code
end

-- The claim record factory is ECSeasons': it creates the same daily fields this file has always
-- read and is the one place that keeps the record's season in step with the running one (a new
-- season starts the milestone mask over; the daily state is untouched). One implementation, so a
-- record can never be created here with a season the season module disagrees with.
local claim = Se.claim

-- Day bucket of the dashboard rollups, one row per currency (ECAdmin adds mint / burn / buyback
-- to the same rows). A pre-v2 bucket carries flat counters from the era when only survivor was
-- ever paid, so those move to byCurrency.survivor verbatim; no other currency is invented, an
-- absent row means "nothing recorded", never a zero. Such a day keeps `legacy = true` so a
-- dashboard can say "no record" for the other currencies instead of reporting a made-up 0.
local function normalise(r)
    if r.v == R.ROLLUP_VERSION and type(r.byCurrency) == "table" then return r end
    local flat = nil
    if r.checkinTotal or r.checkinCount or r.milestoneTotal or r.mint or r.burn or r.buyback then
        flat = {
            checkinTotal = r.checkinTotal or 0, checkinCount = r.checkinCount or 0,
            milestoneTotal = r.milestoneTotal or 0,
            mint = r.mint or 0, burn = r.burn or 0, buyback = r.buyback or 0,
        }
    end
    if type(r.byCurrency) ~= "table" then r.byCurrency = {} end
    if flat and not r.byCurrency[R.CURRENCY] then
        r.byCurrency[R.CURRENCY] = flat
        r.legacy = true
    end
    r.checkinTotal, r.checkinCount, r.milestoneTotal = nil, nil, nil
    r.mint, r.burn, r.buyback = nil, nil, nil
    r.v = R.ROLLUP_VERSION
    return r
end

local function rollup(day)
    local r = md.rollups[day]
    if not r then
        r = { v = R.ROLLUP_VERSION, byCurrency = {} }
        md.rollups[day] = r
        -- keep at most 60 day buckets (spec 20)
        local keys = {}
        for k in pairs(md.rollups) do keys[#keys + 1] = k end
        if #keys > 60 then
            EC.sortSafe(keys, function(a, b) return a < b end)
            for i = 1, #keys - 60 do md.rollups[keys[i]] = nil end
        end
        return r
    end
    return normalise(r)
end

-- Writer's row for one currency on one day (created on demand).
function R.rollupCurrency(day, currency)
    local r = rollup(day)
    local b = r.byCurrency[currency]
    if not b then
        b = { checkinTotal = 0, checkinCount = 0, milestoneTotal = 0, mint = 0, burn = 0, buyback = 0 }
        r.byCurrency[currency] = b
    end
    return b
end

-- Reader's row: nil when that day / currency recorded nothing, so a caller can tell "unknown"
-- from a real zero. Creates no bucket and no row.
function R.rollupPeek(day, currency)
    local r = md.rollups[day]
    if not r then return nil end
    return normalise(r).byCurrency[currency]
end

-- Durable proof of payment, per account: `paid[dayKey] = reward indices paid that day` for the
-- last PAID_DAYS reward days, plus `paidDay`, the newest day key ever paid (a watermark that
-- never moves backwards). The ledger's idempotency map is a bounded LRU -- it forgets -- so it
-- can never be the only evidence that a reward day was already paid: moving the reset hour or
-- the timezone back and forth would otherwise pay the same day again once the key was evicted.
R.PAID_DAYS = 4

local function prunePaid(c)
    local keys = {}
    for k in pairs(c.paid) do keys[#keys + 1] = k end
    if #keys <= R.PAID_DAYS then return end
    EC.sortSafe(keys, function(a, b) return a < b end)   -- "YYYYMMDD" sorts chronologically
    for i = 1, #keys - R.PAID_DAYS do c.paid[keys[i]] = nil end
end

local function markPaid(c, day, index)
    c.paid[day] = index
    if c.paidDay == nil or day > c.paidDay then c.paidDay = day end
    prunePaid(c)
end

-- A reward day older than this account's watermark with no record of its own: whatever it was
-- paid is outside the window, so there is no way to prove how much is left. Fail closed.
-- Safe on a record no read boundary has touched yet (read-only callers pass those), and safe
-- when the watermark exists without its table: unprovable still means blocked, never free.
function R.isBackdated(c, day)
    if c.paidDay == nil or day >= c.paidDay then return false end
    return type(c.paid) ~= "table" or c.paid[day] == nil
end

-- ---------- login streak ----------

-- Consecutive login days, a record shown to the player and nothing else: no payment reads it
-- (design 8.2: no streak multiplier). A reward day counts once the account's connected time that
-- day reaches the first claim's threshold, claimed or not -- a server-wide fuse, a balance cap or
-- a button never pressed must not break it -- while the daily reward is on and the account is not
-- frozen. On the claim record: `streak` (days in the run), `streakDay` (the last day counted) and
-- `streakBest`; a record from before the streak has none of them and starts at 0.
--
-- A run breaks on a day the server was up and the account did not count. That is judged when the
-- run is read, never written at the day flip (the admin lookup only reads). The witness is
-- md.upDays: per reward day, how long this server was up while the daily reward was on. A day it
-- was down, or up for less than the first threshold or a minute (nobody could have counted), breaks nothing;
-- so does a day key skipped by moving the reset hour or the timezone forward. Only the newest
-- UPTIME_DAYS days are kept and md.upFloor is the newest day ever dropped: a run whose last day
-- is older than that cannot be proven unbroken and reads as broken.
R.UPTIME_DAYS = 31
-- Two reward ticks further apart than this are a stalled or suspended process, not time anyone
-- could play: that stretch witnesses nothing, and a reset inside it gives no day its tail.
R.UPTIME_GAP_MS = 5 * R.TICK_MS

-- The run as it stands on `day`: the stored count while no witnessed day since its last day went
-- by without it, else 0. A pure read.
function R.streakOf(c, day)
    local n, last = tonumber(c.streak) or 0, c.streakDay
    if n <= 0 or type(last) ~= "string" then return 0 end
    if day <= last then return n end      -- counted today, or the day moved back: as it was
    if md.upFloor ~= nil and last < md.upFloor then return 0 end
    local need = math.max(R.requiredOnlineMs(0), 60000)   -- threshold 0: a few seconds up is no witness
    for d, up in pairs(md.upDays) do
        if d > last and d < day and up >= need then return 0 end
    end
    return n
end

-- Counts `day` into the run once the account qualifies. A day moved back behind the last day
-- counted neither grows nor resets the run (payments have their own watermark for that case).
local function countDay(username, c, day)
    if c.streakDay == day or c.playedMs < R.requiredOnlineMs(0) then return end
    if c.streakDay ~= nil and day < c.streakDay then return end
    if not R.checkinOn() or L.isFrozen(username) then return end
    c.streak = R.streakOf(c, day) + 1
    c.streakDay = day
    if c.streak > (tonumber(c.streakBest) or 0) then c.streakBest = c.streak end
end

-- Adds `add` to `day`'s uptime. A day not on record yet first drops the oldest days beyond
-- UPTIME_DAYS, itself included: a day older than every day kept (the clock set back over a
-- restart) is not kept, and whatever is dropped raises md.upFloor.
local function addUptime(day, add)
    local up = md.upDays
    if up[day] == nil then
        local keys = { day }
        for d in pairs(up) do keys[#keys + 1] = d end
        if #keys > R.UPTIME_DAYS then
            EC.sortSafe(keys, function(a, b) return a < b end)   -- "YYYYMMDD" sorts chronologically
            local dropped = false
            for i = 1, #keys - R.UPTIME_DAYS do
                local d = keys[i]
                up[d] = nil
                if d == day then dropped = true end
                if md.upFloor == nil or d > md.upFloor then md.upFloor = d end
            end
            if dropped then return end
        end
    end
    up[day] = (up[day] or 0) + add
end

-- The server was up from `prev` to `ms`: two reward ticks at most UPTIME_GAP_MS apart with the
-- daily reward on at both (R.onTick checks). Each reward day gets its own part, the one before a
-- reset included, so a day up from end to end adds up to a whole day.
local function noteUptime(prev, ms, day)
    local start = R.dayStartMs(ms)
    if prev < start then addUptime(R.dayKey(prev), start - prev) end
    local from = math.max(prev, start)
    if ms > from then addUptime(day, ms - from) end
end

-- The time an account's reward day is read at: a host clock put back a little, over the reset, takes
-- nobody out of the day already counted to.
local function rewardMs(username, ms)
    local counted = countedUntil[username]
    return counted and counted > ms and counted - ms <= 3600000 and counted or ms
end

-- Reward-day bucket of one claim record plus the one-shot migration of a pre-N record. Runs at
-- every read boundary (state, check-in, tick) is an online sighting for this account.
local function touchDay(username, c, day)
    local legacy = c.claimedCount == nil
    if type(c.paid) ~= "table" then
        -- Record from before the watermark existed. Whatever it can still prove about a payment
        -- is moved into the watermark *first*, before any day switch and before the legacy field
        -- is dropped, and for whichever day it names -- not only today. The first read after
        -- midnight must not be the moment the only evidence of yesterday's payment disappears:
        -- the ledger's LRU is allowed to forget it, and a revisited day would then pay again.
        c.paid = {}
        if legacy then
            if type(c.checkinDay) == "string" and c.checkinDay ~= "" then markPaid(c, c.checkinDay, 1) end
        elseif c.day ~= nil and c.claimedCount > 0 then
            markPaid(c, c.day, c.claimedCount)
        end
    end
    if c.day ~= day then
        c.day = day
        c.playedMs = 0
        c.claimedCount = c.paid[day] or 0    -- back on a day we paid: it keeps what it already got
    end
    if legacy then
        -- A pre-N record paid at most once a day. Today's status comes from the watermark seeded
        -- above; the ledger is asked as a second witness for a record whose day mark was lost
        -- while the payment stands. Then the legacy field goes, leaving one truth behind.
        local paid = c.paid[day] ~= nil
        if not paid and L.priorResult(R.legacyRequestId(username, day)) ~= nil then
            paid = true
            markPaid(c, day, 1)
        end
        c.claimedCount = paid and (c.paid[day] or 1) or 0
        c.checkinDay = nil
    end
    c.claimBasePlayedMs = nil    -- retire the old payment-time anchor without changing progress
    countDay(username, c, day)
end

-- ---------- milestones ----------

local function parseList(str, count)
    local out = {}
    for token in string.gmatch(tostring(str or ""), "[^;%s]+") do
        local n = tonumber(token)
        if n and n > 0 then out[#out + 1] = math.floor(n) end
        if #out >= count then break end
    end
    return out
end

function R.milestones()
    local days = parseList(EC.sandbox("MilestoneDays", "1;3;7;14;30"), R.MAX_MILESTONES)
    local amounts = parseList(EC.sandbox("MilestoneAmounts", "100;150;250;400;1000"), R.MAX_MILESTONES)
    local list = {}
    for i = 1, math.min(#days, #amounts) do
        list[i] = { index = i, days = days[i], amount = amounts[i] }
    end
    return list
end

local function hasBit(mask, index)
    return math.floor(mask / (2 ^ (index - 1))) % 2 == 1
end

local function setBit(mask, index)
    if hasBit(mask, index) then return mask end
    return mask + 2 ^ (index - 1)
end

function R.grantMilestones(player, ms)
    local hours = observeSurvival(player, ms)
    if type(hours) ~= "number" then return end
    local season = seasonId()
    if season == nil then return end
    local username = S.principal(player)
    local c = claim(username)
    if c == nil then return end
    local daysSurvived = hours / 24
    for _, m in ipairs(R.milestones()) do
        if daysSurvived >= m.days and not hasBit(c.milestones, m.index) then
            local res = L.credit(username, R.CURRENCY, m.amount, R.MINT_ACCOUNT, {
                kind = "milestone", reasonCode = "survival_milestone",
                requestId = "survival:" .. username .. ":" .. season .. ":" .. m.index,
                payload = { milestone = m.index, days = m.days, season = season },
            })
            if res.ok then
                c.milestones = setBit(c.milestones, m.index)
                local b = R.rollupCurrency(R.dayKey(ms), R.CURRENCY)
                b.milestoneTotal = b.milestoneTotal + m.amount
                S.reply(player, "milestone.granted", { index = m.index, days = m.days, amount = m.amount, currency = R.CURRENCY })
            elseif res.error ~= "account_frozen" then
                -- Frozen accounts simply retry next scan; anything else is worth a log line.
                EC.log("milestone " .. m.index .. " for " .. username .. " failed: " .. tostring(res.error))
            end
        end
    end
end

-- ---------- connected time + tick ----------

-- Real connected time and nothing else: what accrues is the wall-clock gap between two moments
-- the server saw *this very session* online (the tick scan of getOnlinePlayers, or one of the
-- player's own commands). The anchor is volatile (process memory) and carries the IsoPlayer
-- instance it was taken from, so a reconnect or a character change -- a different instance for
-- the same username, even within one tick -- starts a new session instead of swallowing the
-- offline gap in between. No position or AFK heuristic: being connected is what is paid for.
--
-- Deliberately conservative in one direction only: the tail between the last observation and a
-- disconnect (at most R.TICK_MS) is dropped, never guessed. Offline time is never counted.
-- Entry points are the tick, the player's own commands, `hello` and a respawn, so the guard on
-- md belongs here: nothing may touch a claim record before the ModData root is installed.
function R.observe(player, ms)
    if not md then return false, "not_ready" end
    local username = S.principal(player)
    if username == nil then return false, "not_ready" end
    local anchor = sessions[player]
    if not anchor then
        -- nothing counted yet, but a host clock put back must not make time out of the jump either
        sessions[player], countedUntil[username] = ms, countedUntil[username] or ms
        return true
    end
    anchor = math.max(anchor, countedUntil[username] or anchor)
    if ms <= anchor then sessions[player] = ms; return true end
    local c, err = claim(username)
    if c == nil then
        EC.log("reward observation failed for " .. tostring(username) .. ": " .. tostring(err))
        return false, err
    end
    sessions[player], countedUntil[username] = ms, ms
    local day, start = R.dayKey(ms), R.dayStartMs(ms)
    -- A reward day that flipped inside a gap no longer than UPTIME_GAP_MS: the part before the
    -- reset still belongs to the day it ran in, for that day's place in the login streak (its claims
    -- closed at the reset). Only while the daily reward was on at the last tick, as for uptime.
    if upOn and anchor < start and ms - anchor <= R.UPTIME_GAP_MS and c.day == R.dayKey(anchor) then
        c.playedMs = (tonumber(c.playedMs) or 0) + (start - anchor)
        countDay(username, c, c.day)
    end
    touchDay(username, c, day)
    -- The new reward day only gets its own part of the gap.
    local from = math.max(anchor, start)
    if ms > from then c.playedMs = c.playedMs + (ms - from) end
    return true
end

-- Why the next daily claim would be refused right now, or nil when it would be paid. The one rule
-- R.state and the tick's change check share: plain reads, no table of its own and no survival
-- lookup, so the tick can ask it for every online player each minute (a steps list that is not
-- valid is logged once per text, in R.amountFor). `c` is already touched to the current reward
-- day; `cur` is the reward currency's Cfg.currency view (nil: not loaded).
local function blockedReason(username, c, cur)
    if not R.checkinOn() then
        -- CheckinAmount 0 turns the daily reward off outright (zeroOff): no zero-value credit, no
        -- consumed index, no receipt. Survival milestones have their own amounts and keep running.
        -- A CheckinAmountSteps list that is not valid keeps it off the same way (R.amountFor).
        return "checkin_disabled"
    end
    if R.isBackdated(c, c.day) then
        -- The server clock / reset hour moved the reward day back behind what this account was
        -- already paid, and that day is no longer in its own window: pay nothing rather than pay
        -- a day twice. Moving forward again restores normal service.
        return "day_reverted"
    end
    if cur ~= nil and cur.enabled == false then return "currency_disabled" end
    if L.isFrozen(username) then return "account_frozen" end
    local claimed = c.claimedCount
    if R.dailyLimit() - claimed <= 0 then return "daily_limit_reached" end
    local amount = R.amountFor(claimed + 1)
    if R.requiredOnlineMs(claimed) - c.playedMs > 0 then
        return claimed > 0 and "interval_not_elapsed" or "not_enough_playtime"
    end
    local cap = EC.sandbox("CheckinServerDailyCap", 0)
    if cap > 0 then
        local bucket = R.rollupPeek(c.day, R.CURRENCY)
        if (bucket and bucket.checkinTotal or 0) + amount > cap then return "cap_exceeded" end
    end
    if cur ~= nil and type(cur.balanceMax) == "number"
        and L.getBalance(username, R.CURRENCY).available + amount > cur.balanceMax then
        -- Knowable up front: the ledger would refuse this credit as balance_cap, so the page says
        -- so instead of offering a button that fails.
        return "balance_cap"
    end
    return nil
end

-- The tick's half of the reward push (R.pushState sends, this decides): a player whose claim
-- opened or closed since the rewards.state it was sent last gets a fresh one, and so does an open
-- claim whose reward day or index moved on (what the client claims with; another object of the
-- account can take an index), and a day just counted into the login streak, claim open or not; a
-- closed one stays closed on the new day without a word. Every other tick sends nothing. A player
-- owed a push (nil) counts as changed. This is what lights the toolbar entry's dot while every
-- window is closed (ECFloatButton).
local function pushIfChanged(player, username, ms, day, cur)
    local last = told[player]
    local c = claim(username)
    if c == nil then
        -- An unreadable record backs no claim: the player gets the error unless the error is what
        -- it was sent last, then nothing until the record reads again.
        if last ~= false then R.pushState(player, ms) end
        return
    end
    local at = rewardMs(username, ms)
    if at ~= ms then day = R.dayKey(at) end
    touchDay(username, c, day)
    local can = blockedReason(username, c, cur) == nil
    if last and can == last.canClaim
        and (not can or (c.day == last.day and c.claimedCount == last.claimed))
        and (c.streakDay ~= day or last.counted == day) then
        return
    end
    R.pushState(player, ms)
end

function R.onTick()
    if not md then return end
    local ms = EC.now()
    if ms - lastTick < R.TICK_MS then return end
    local prev = lastTick
    lastTick = ms
    local day = R.dayKey(ms)
    -- Uptime only for a stretch the daily reward was on at both ends: switching it on just before
    -- a tick must not witness the minute before it, nor switching it off just after one.
    local on = R.checkinOn()
    if prev > 0 and on and upOn and ms - prev <= R.UPTIME_GAP_MS then noteUptime(prev, ms, day) end
    local cur = Cfg and Cfg.currency and Cfg.currency(R.CURRENCY) or nil
    local seen = {}
    S.forEachOnline(function(p, username)
        if not S.nextWork() then return true end        -- the other players' milestones wait for the next start
        local ok, err = pcall(function()
            R.observe(p, ms)
            R.grantMilestones(p, ms)   -- first: a milestone credit can take the balance to its cap
            pushIfChanged(p, username, ms, day, cur)
        end)
        if not ok then EC.log("reward tick failed for " .. tostring(username) .. ": " .. tostring(err)) end
        seen[username], seen[p] = true, true
    end)
    upOn = on   -- after the scan: R.observe's reset tail asks how it was at the last tick
    for p in pairs(sessions) do
        if not seen[p] then sessions[p] = nil end
    end
    for account in pairs(countedUntil) do
        if not seen[account] then countedUntil[account] = nil end
    end
    for p in pairs(told) do
        if not seen[p] then told[p] = nil end
    end
end

-- ---------- check-in ----------

function R.dailyLimit()
    local n = math.floor(tonumber(EC.sandbox("CheckinDailyLimit", 1)) or 1)
    if n < 1 then n = 1 elseif n > 24 then n = 24 end
    return n
end

-- What the index-th claim of a reward day pays: CheckinAmountSteps names each claim in order and
-- its last number repeats past the end; empty, every claim pays CheckinAmount. CheckinAmount stays
-- the off switch (0 = no daily reward) whatever the steps say - callers check it first.
-- nil when the steps are set but are not a list the admin page would store (the option's own
-- schema: whole numbers in range, item count, no empty item): such a list keeps the check-in off,
-- never pays part of it.
local stepsRaw, stepsList = nil, nil   -- the last text parsed and its list (false: no list)
local function steps()
    local raw = EC.sandbox("CheckinAmountSteps", "")
    if raw ~= stepsRaw then
        stepsRaw = raw
        if string.match(raw, "^%s*$") then
            stepsList = false
        else
            stepsList = EC.parseIntList(raw, EC.OPTION_BY_KEY.CheckinAmountSteps)
            if not stepsList then
                EC.log("sandbox CheckinAmountSteps is not a valid list, the daily check-in stays off: " .. raw)
            end
        end
    end
    return stepsList
end

function R.amountFor(index)
    local list = steps()
    if list == false then return EC.sandbox("CheckinAmount", 30) end
    if not list then return nil end
    return list[math.min(math.max(1, index), #list)]
end

-- The daily reward's one on-switch: CheckinAmount above 0 and no steps list that is not valid.
-- Payment, the login run and the uptime that witnesses a missed day all ask this, so a day the
-- check-in was off for either reason breaks nobody's run.
function R.checkinOn()
    return EC.sandbox("CheckinAmount", 30) > 0 and steps() ~= nil
end

function R.intervalMs()
    local n = math.floor(tonumber(EC.sandbox("CheckinIntervalMinutes", 60)) or 60)
    if n < 1 then n = 1 elseif n > 1440 then n = 1440 end
    return n * 60000
end

-- Shared with the read-only admin view: current settings, not a saved payment-time anchor.
function R.requiredOnlineMs(claimed)
    local firstMs = math.max(0, EC.sandbox("CheckinMinPlaytimeMinutes", 15)) * 60000
    return math.max(firstMs, claimed * R.intervalMs())
end

-- One identity per (account, reward day, reward index). The ledger refuses the second post of the
-- same one, which is what makes a resend, a revisited day key (reset hour / timezone moved) and a
-- restart idempotent. The pre-N form carried no index; it is read for migration, never written.
function R.requestId(username, day, index)
    return "checkin:" .. username .. ":" .. day .. ":" .. tostring(index)
end

function R.legacyRequestId(username, day)
    return "checkin:" .. username .. ":" .. day
end

function R.state(username, ms)
    if not md then return nil, "not_ready" end
    local c, claimErr = claim(username)
    if c == nil then return nil, claimErr end
    ms = rewardMs(username, ms)
    touchDay(username, c, R.dayKey(ms))
    local prog, survivalErr = progressOf(username)
    local day = c.day
    local limit = R.dailyLimit()
    local claimed = c.claimedCount
    local remainingClaims = math.max(0, limit - claimed)
    local intervalMs = R.intervalMs()
    local requiredOnlineMs = R.requiredOnlineMs(claimed)
    local remainingOnlineMs = math.max(0, requiredOnlineMs - c.playedMs)
    -- the next claim: today's next one, or tomorrow's first once today's are all taken
    local amount = EC.sandbox("CheckinAmount", 30)
    if amount > 0 then amount = R.amountFor(remainingClaims > 0 and claimed + 1 or 1) or 0 end
    local cap = EC.sandbox("CheckinServerDailyCap", 0)
    local bucket = R.rollupPeek(day, R.CURRENCY)
    local paidToday = bucket and bucket.checkinTotal or 0
    local blocked = blockedReason(username, c, Cfg and Cfg.currency and Cfg.currency(R.CURRENCY) or nil)
    return {
        day = day,
        amount = amount,
        currency = R.CURRENCY,
        claimedCount = claimed,
        dailyLimit = limit,
        remainingClaims = remainingClaims,
        playedMs = c.playedMs,
        requiredOnlineMs = requiredOnlineMs,
        remainingOnlineMs = remainingOnlineMs,
        intervalMs = intervalMs,
        canClaim = blocked == nil,
        blockedReason = blocked,
        nextResetMs = R.nextResetMs(ms),
        serverCap = cap,
        serverPaidToday = paidToday,
        -- the login streak: the run as it stands today, the longest one, and whether today counted
        streak = R.streakOf(c, day),
        streakBest = tonumber(c.streakBest) or 0,
        streakToday = c.streakDay == day,
        milestones = c.milestones,
        milestoneList = R.milestones(),
        season = seasonId(),
        -- The season block: the number a page shows, the hours of the current life and this
        -- season's best, plus whether the server could confirm them at all. Absent means
        -- unknown - never 0, which would read as "you died just now".
        seasonNumber = prog and prog.seasonNumber or nil,
        survivalHours = prog and prog.currentHours or nil,
        bestSurvivalHours = prog and prog.bestHours or nil,
        survivalKnown = prog ~= nil and prog.known == true,
        survivalIncomplete = prog ~= nil and prog.incomplete == true,
        survivalError = survivalErr,
    }
end

-- The claim itself. `args` is mandatory and complete: the reward day and the reward index the
-- client believes is next, plus its own requestId for echoing. A missing or malformed field is
-- invalid_args -- there is no bare form, so a client can never claim without naming what it
-- thinks it is claiming. A request whose day or index does not match the server is refused as
-- stale_request instead of silently becoming the *next* index: a resend must never turn into a
-- second reward once the interval happens to have elapsed. The ledger identity stays
-- server-built (day + index); the client requestId is echoed, never trusted as the idem key.
local function doCheckin(username, ms, args)
    if type(args) ~= "table" then return { ok = false, error = "invalid_args" } end
    local wantDay, wantIndex, requestId = args.day, args.rewardIndex, args.requestId
    if type(wantDay) ~= "string" or wantDay == "" then return { ok = false, error = "invalid_args" } end
    if type(wantIndex) ~= "number" or wantIndex ~= math.floor(wantIndex) or wantIndex < 1 then
        return { ok = false, error = "invalid_args" }
    end
    if type(requestId) ~= "string" or requestId == "" or #requestId > 64 or string.find(requestId, "%c") then
        return { ok = false, error = "invalid_args" }
    end
    local st, stateErr = R.state(username, ms)
    if st == nil then return { ok = false, error = stateErr } end
    local nextIndex = st.claimedCount + 1
    if wantDay ~= st.day or wantIndex ~= nextIndex then
        return {
            ok = false, error = "stale_request", currency = st.currency, day = st.day,
            rewardIndex = nextIndex, claimedCount = st.claimedCount, dailyLimit = st.dailyLimit,
            remainingClaims = st.remainingClaims, nextResetMs = st.nextResetMs,
        }
    end
    if not st.canClaim then
        return {
            ok = false, error = st.blockedReason, currency = st.currency,
            claimedCount = st.claimedCount, dailyLimit = st.dailyLimit, remainingClaims = st.remainingClaims,
            playedMs = st.playedMs, requiredOnlineMs = st.requiredOnlineMs,
            remainingOnlineMs = st.remainingOnlineMs, nextResetMs = st.nextResetMs,
        }
    end
    local c, claimErr = claim(username)
    if c == nil then return { ok = false, error = claimErr } end
    local index = c.claimedCount + 1
    local res = L.credit(username, R.CURRENCY, st.amount, R.MINT_ACCOUNT, {
        kind = "checkin", reasonCode = "daily_checkin",
        requestId = R.requestId(username, st.day, index),
        payload = { day = st.day, rewardIndex = index },
    })
    if not res.ok then return { ok = false, error = res.error, currency = R.CURRENCY, nextResetMs = st.nextResetMs } end
    if res.duplicate then
        -- The ledger already paid this (day, index): the counter was reset under us, e.g. the day
        -- key was revisited after the reset hour / timezone moved. No money moved, so no rollup
        -- and no success; the counter only catches up so the next claim asks for the next index
        -- instead of retrying a paid one forever.
        c.claimedCount = index
        markPaid(c, st.day, index)
        return {
            ok = false, error = "already_claimed", currency = R.CURRENCY, rewardIndex = index,
            claimedCount = index, dailyLimit = st.dailyLimit,
            remainingClaims = math.max(0, st.dailyLimit - index), nextResetMs = st.nextResetMs,
        }
    end
    c.claimedCount = index
    markPaid(c, st.day, index)          -- durable: never rely on the ledger's LRU alone
    local b = R.rollupCurrency(st.day, R.CURRENCY)
    b.checkinTotal = b.checkinTotal + st.amount
    b.checkinCount = b.checkinCount + 1
    return {
        ok = true, amount = st.amount, currency = R.CURRENCY, rewardIndex = index,
        claimedCount = index, dailyLimit = st.dailyLimit,
        remainingClaims = math.max(0, st.dailyLimit - index),
        balance = L.getBalance(username, R.CURRENCY).available,
        txId = res.txId, nextResetMs = st.nextResetMs,
    }
end

-- Returns { ok, ... , requestId (echo), state } -- every reply carries the state the claim left
-- behind, so a client can never act on the snapshot it sent the request with.
function R.checkin(player, args)
    local ms = EC.now()
    local username = S.principal(player)
    local observed, observeErr = R.observe(player, ms)
    local _, survivalErr = observeSurvival(player, ms)
    local result = observed == false and { ok = false, error = observeErr } or doCheckin(username, ms, args)
    if type(args) == "table" and type(args.requestId) == "string" then result.requestId = args.requestId end
    local state, stateErr = R.state(username, EC.now())
    if state and survivalErr then
        state.survivalKnown, state.survivalHours, state.bestSurvivalHours = false, nil, nil
        state.survivalError = survivalErr
    end
    result.state, result.stateError = state, stateErr
    result.day = state and state.day or nil
    -- The reply's state never went through R.pushState and the client may drop it (a superseded
    -- request id, or an older number than a push it already has): this player is owed a push, so
    -- the next tick sends what is true by then, also when the next claim opens before any tick saw
    -- this one close.
    told[player] = nil
    return stamp(result)
end

-- One player's reward snapshot, pushed now: observe first so the connected time in it is current,
-- then reply. This is the whole publish path for this page -- the player's own rewards.state, the
-- login handshake, the tick's change check (pushIfChanged), the option-change fan-out, and any
-- module that changes something the snapshot's eligibility depends on (freezing an account
-- changes canClaim, and a wallet push cannot say that). `ms` lets a fan-out share one clock
-- reading; omitted, it is taken here.
function R.pushState(player, ms)
    if not md then return end
    ms = ms or EC.now()
    local observed, observeErr = R.observe(player, ms)
    local _, survivalErr = observeSurvival(player, ms)
    local username = S.principal(player)
    local state, stateErr = R.state(username, ms)
    if observed == false or state == nil then
        S.reply(player, "rewards.state", stamp({ ok = false, error = observeErr or stateErr or "data_unreadable" }))
        told[player] = false
        return
    end
    if survivalErr then
        state.survivalKnown, state.survivalHours, state.bestSurvivalHours = false, nil, nil
        state.survivalError = survivalErr
    end
    S.reply(player, "rewards.state", stamp(state))
    -- What pushIfChanged compares with, written once the reply is out: a reply that threw keeps
    -- the record of what was delivered before it, so a tick still finds the difference and sends.
    told[player] = { canClaim = state.canClaim, day = state.day, claimed = state.claimedCount,
        counted = state.streakToday and state.day or nil }
end

-- A rewards option changed at runtime: refresh every online player's snapshot now instead of
-- leaving the reward page to its 30 s poll (ECPanel.prerender).
function R.pushAll()
    if not md then return end
    local ms = EC.now()
    S.forEachOnline(function(p) R.pushState(p, ms) end)
end

-- ---------- commands ----------

S.handlers["rewards.state"] = function(player, args)
    R.pushState(player, EC.now())
end

S.handlers["rewards.checkin"] = function(player, args)
    S.reply(player, "rewards.checkin", R.checkin(player, args))
end

-- Session start, so connected time counts from the moment the player is actually there instead
-- of from the first reward tick after it (up to R.TICK_MS of a real session was lost that way),
-- and the reward state sent with it, so the toolbar entry and the panel's rail know whether a
-- claim is open from login on, before any page asked (R.pushState observes first).
-- `hello` is the client's first command after login (ECServer handlers.hello); the wrapper keeps
-- whatever other modules already chained onto it -- ECMailbox reconciles there too. The season
-- is told as well: `hello` is a real command from a player who is actually in the online list,
-- which is the only kind of sighting survival time may be observed from.
local prevHello = S.handlers.hello
S.handlers.hello = function(player, args)
    local ms = EC.now()
    if prevHello then prevHello(player, args) end
    local ok, err = pcall(R.pushState, player, ms)
    if not ok then EC.log("reward session start failed for " .. S.claimedName(player) .. ": " .. tostring(err)) end
end

-- An unregistered creation object does not start a clock. The first real sighting does.
function R.onNewGame(player)
    if not md or not S.storageActive() or not S.registered(player) then return end
    local ok, err = pcall(R.observe, player, EC.now())
    if not ok then EC.log("reward session restart failed: " .. tostring(err)) end
end

S.Rewards = R
S.onInit(R.init)
S.addTick(R.onTick)
Events.OnNewGame.Add(R.onNewGame)

return R
