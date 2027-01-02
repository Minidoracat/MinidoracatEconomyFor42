-- MinidoracatEconomyFor42 — client side (MP client only; the dedicated server never loads this dir).
--
-- Login request shape (pitfalls.md "MP client 不可在 OnGameStart 直接送 sendClientCommand",
-- IngameState.java:762-775, LuaManager.java:8912-8924): OnGameStart only registers a one-shot
-- OnTick handler; the handler removes itself first, then sends. Stage A18 measured the server
-- receiving it ~23 ms later. Death -> new character does NOT pass through OnGameStart again
-- (stage A6); the server handles that path itself (spec 19.7 rule five).

if not MinidoracatEconomy or not MinidoracatEconomy.makeId then
    require "MinidoracatEconomy/ECCore"
end
if not MinidoracatEconomy.Options then
    require "MinidoracatEconomy/ECOptions"
end
local EC = MinidoracatEconomy
if not EC or not EC.makeId then
    error("MinidoracatEconomy shared core failed to load")
end

EC.Client = EC.Client or {}
local C = EC.Client

-- The read gate the snapshot reads below and the three history pages of the panel share; it
-- hangs off C, so it is loaded once C exists.
require "MinidoracatEconomy/ECReadGate"

C.session = nil          -- hello.ack payload from the current server process
C.unclaimed = 0          -- pending mailbox items; every reply that knows the number refreshes it

C.offReason = nil        -- why the server runs no economy this session (a key of IGUI_..._Off_*)

local function send(command, args)
    if C.offReason then return end
    sendClientCommand(getPlayer(), EC.COMMAND_MODULE, command, args or {})
end

-- hello.ack and every reply that touches the mailbox (mail.list/claim, shop.buy, market.buy/
-- cancel/notice) carry the pending count: the float button and the Mail tab paint it as a
-- bubble without a page of their own being open. A refused name has no mailbox here: one landing
-- after identity.unverified left the server before it. Only the new handshake can
-- restore the count while the old session is still locked.
local function setUnclaimed(args)
    local n = tonumber(args.unclaimed)
    if n and (not C.identityUnverified or args == C.session) then C.unclaimed = math.max(0, math.floor(n)) end
end

local handlers = {}
C.handlers = handlers

local function notify(listeners, label, ...)
    for _, fn in ipairs(listeners) do
        local ok, err = pcall(fn, ...)
        -- a table another mod raised may fail to become text as well
        if not ok then EC.log(label .. " listener failed: " .. (type(err) == "table" and "(a table)" or tostring(err))) end
    end
end

-- MinidoracatEconomy.v1.Client.onShopChanged: called without arguments whenever what getShopItem
-- answers may have moved (the shop snapshot, this player's counts, the currencies, the account).
C.shopStateListeners = {}
local function shopStateChanged() notify(C.shopStateListeners, "shopState") end

-- The currencies of a handshake, a push or an admin reply, unless a newer snapshot already landed:
-- server commands arrive reliable but unordered. An admin reply may carry no options, so their
-- revision (C.optionsRev) is another one.
local function takeCurrencies(args)
    local rev = tonumber(args.optionsRev)
    if type(args.currencies) ~= "table" or (rev and C.currenciesRev and rev < C.currenciesRev) then return false end
    C.currencies, C.currenciesRev = args.currencies, rev or C.currenciesRev
    return true
end
function C.adoptCurrencies(args)
    if takeCurrencies(args) then shopStateChanged() end
end

-- ---------- the five snapshot reads ----------
-- wallet.state, shop.list, mail.list, market.mine and auction.mine take no parameters at all:
-- every caller -- a page that came into view, a views.changed notice, the reply of a purchase
-- or of a claim -- asks for the very same thing, "the newest one". So they share one gate per
-- command (ECReadGate: the server's own command window, one read in flight, only the newest
-- wish kept). A write reply and a page can no longer knock each other's read out of that
-- window: the second ask is remembered and goes out when the first is answered, instead of
-- being dropped by the server without a reply and lost.
--
-- Whether a read is owed at all stays the caller's decision (a page that is not on screen asks
-- for nothing); this owns the timing only. The wish is flushed by a one-shot OnTick that is
-- added while a read is owed and removes itself again the moment none is, so an idle client
-- polls nothing.
local snapshotGates = {}
local snapshotPumping = false

local function snapshotPump()
    local owed = false
    for _, gate in ipairs(snapshotGates) do
        local query, requestId = gate.sentQuery, gate.sentId
        gate:pump(true)
        if gate.onTimeout and gate:expired() then gate.onTimeout(query, requestId) end
        if gate.wanted == true or (gate.onTimeout and gate.pending ~= nil) then owed = true end
    end
    if not owed then
        snapshotPumping = false
        Events.OnTick.Remove(snapshotPump)
    end
end

local function snapshotRead(command, encode, onTimeout)
    local gate
    gate = C.ReadGate.create(function(query, requestId)
        local args = encode and encode(query) or {}
        args.requestId = requestId
        gate.sentQuery = query
        send(command, args)
    end)
    gate.onTimeout = onTimeout
    snapshotGates[#snapshotGates + 1] = gate
    return gate
end

local function askSnapshot(gate, query)
    if query == nil then query = true end
    gate:want(query, true)
    if (gate.wanted == true or (gate.onTimeout and gate.pending ~= nil)) and not snapshotPumping then
        snapshotPumping = true
        Events.OnTick.Add(snapshotPump)
    end
end

local walletSnapshot = snapshotRead("wallet.state")
local shopSnapshot = snapshotRead("shop.list")
local mailSnapshot = snapshotRead("mail.list")
local listingsSnapshot = snapshotRead("market.mine")
local auctionsSnapshot = snapshotRead("auction.mine")

-- The radio the trade terminals own, as the server sees it right now: { frequency, category,
-- enabled (either mode), relayEnabled, range, summaryEnabled }. hello.ack brings the state of
-- the session, the `config` broadcast every later change of it -- a new frequency is registered
-- on the spot instead of waiting for the next login. A broadcast that carries no radio at all
-- (a currency or option change) leaves the last known one alone.
C.radio = nil

-- Read the native registry instead of caching a successful registration: its instance may
-- change between sessions, and addChannelName appends knownFrequencies even on overwrite
-- (ZomboidRadio.java:135-168). A failed registration must remain eligible on the next snapshot.

local function applyRadio(info)
    C.radio = info
    local frequency = info and tonumber(info.frequency)
    if not frequency or not info.enabled then return end
    local ok, err = pcall(function()
        local radio = getZomboidRadio()
        if not radio then
            EC.log("radio channel registration: no native instance")
            return
        end
        local name = getText("IGUI_MinidoracatEconomy_Radio_Channel")
        if radio:getChannelName(frequency) ~= name then
            radio:addChannelName(name, frequency, info.category or "Economy")
        end
    end)
    if not ok then EC.log("radio channel registration failed: " .. tostring(err)) end
end

handlers["hello.ack"] = function(args)
    -- An account change has already cleared the previous session.
    if C.session and C.session.shopThrough and args.shopThrough then
        args.shopThrough = math.max(C.session.shopThrough, args.shopThrough)
    end
    C.session = args
    -- a handshake built before a config push that already landed keeps the newer switches
    local rev = tonumber(args.optionsRev)
    if rev == nil or C.optionsRev == nil or rev >= C.optionsRev then
        C.options = type(args.options) == "table" and args.options or nil
        C.optionsRev = rev
    end
    takeCurrencies(args)
    C.seasonState = type(args.seasonState) == "table" and args.seasonState or nil
    setUnclaimed(args)
    -- a server older than deposit sources sends none: its deposits are all Discord's
    C.exchangeSources = type(args.exchangeSources) == "table" and args.exchangeSources or nil
    if type(args.terminals) == "table" then C.terminals = args.terminals end
    C.setMapAtms(args.atms)
    applyRadio(type(args.radio) == "table" and args.radio or nil)
    EC.log("session epoch=" .. tostring(args.epoch) .. " loadedSeq=" .. tostring(args.loadedSeq)
        .. " server=" .. tostring(args.version) .. " remoteReadOnly=" .. tostring(args.remoteReadOnly)
        .. " currencies=" .. tostring(args.currencies and #args.currencies or 0)
        .. " terminals=" .. tostring(args.terminals and #args.terminals or 0))
    -- The item menu uses the cached catalog. Refresh on login if this wallet missed a broadcast.
    if not C.shop or (args.shopThrough and args.shopThrough > (C.shop.through or 0)) then C.requestShop() end
    shopStateChanged()
    -- an open leaderboard learns the switches that came with this session (a board may be off)
    notify(C.leaderboardListeners, "leaderboard", "config", args)
end

-- Who this client is to the server (hello.ack): `account` owns the money, the mail and the
-- records. Historical aliases may use a different wallet; only the server decides.
local function localName()
    local ok, value = pcall(function() return getPlayer():getUsername() end)
    if ok and type(value) == "string" and value ~= "" then return value end
    return nil
end

local function sessionName(key)
    local value = not C.identityUnverified and C.session and C.session[key]
    if type(value) == "string" and value ~= "" then return value end
    return localName()
end

function C.account() return sessionName("account") end
function C.login() return sessionName("login") end
-- Is `name` this client's own account or login?
function C.isMe(name) return name ~= nil and (name == C.account() or name == C.login()) end

local leaderboardGate
local seasonGeneration, leaderboardSentGeneration = 0, nil
local function optionValue(options, key)
    local option = options and options[key]
    if type(option) == "table" then return option.value end
end
-- The live value of one server option, from the snapshot hello.ack and every `config` push carry.
function C.option(key) return optionValue(C.options, key) end

-- Runtime currency changes (name override, enabled, rates) pushed by the server.
handlers["config"] = function(args)
    -- a deposit source was taken or renamed (ECExchange): the push carries the whole table
    if type(args.exchangeSources) == "table" then C.exchangeSources = args.exchangeSources end
    local rev = tonumber(args.optionsRev)
    -- server commands arrive reliable but unordered: an older snapshot never replaces a newer one
    local fresh = rev == nil or C.optionsRev == nil or rev >= C.optionsRev
    C.adoptCurrencies(args)
    if fresh and type(args.options) == "table" then
        C.optionsRev = rev
        local changed = optionValue(C.options, "LeaderboardEnabled") ~= optionValue(args.options, "LeaderboardEnabled")
            or optionValue(C.options, "LeaderboardWealthEnabled") ~= optionValue(args.options, "LeaderboardWealthEnabled")
            or optionValue(C.options, "LeaderboardShowAmounts") ~= optionValue(args.options, "LeaderboardShowAmounts")
        C.options = args.options
        if changed then
            C.leaderboard, C.leaderboardError = nil, nil
            leaderboardGate:clear()
            -- the read on the wire is abandoned, not answered: the next one still waits the window
            if leaderboardGate.pending ~= nil then leaderboardGate.doneAt = EC.now() end
            leaderboardGate.pending, leaderboardGate.sentId = nil, nil
            leaderboardGate.query, leaderboardGate.settled = nil, true
            notify(C.leaderboardListeners, "leaderboard", "config", args)
        end
    end
    -- a config push that carries a radio replaces it (a frequency, a range or a switch changed);
    -- one that does not is about something else and leaves the known radio in place
    if type(args.radio) == "table" then applyRadio(args.radio) end
    -- the remote read-only switch is a runtime option now: the session mirrors the live value
    if args.remoteReadOnly ~= nil and C.session then C.session.remoteReadOnly = args.remoteReadOnly end
end

-- Display name: admin override -> translation key -> id. Never cache the result across ticks.
function C.currencyName(id)
    local cur = C.currency(id)
    if cur and cur.nameOverride then return cur.nameOverride end
    local static = EC.CURRENCIES[id]
    if static then return getText(static.nameKey) end
    return tostring(id)
end

-- Display name of an external deposit source: the server's table (hello.ack, `config` pushes),
-- else the id itself. Names are data the source sent, shown as they are.
function C.exchangeSourceName(id)
    local name = type(C.exchangeSources) == "table" and C.exchangeSources[id] or nil
    if type(name) == "string" and name ~= "" then return name end
    if id == EC.EXCHANGE_SOURCE_DEFAULT then return "Discord" end
    return tostring(id)
end

function C.currency(id)
    for _, cur in ipairs(C.currencies or {}) do
        if cur.id == id then return cur end
    end
    return nil
end

-- Rewards (server-authoritative; the UI in stage B6 renders C.rewards and listens via C.onRewards)
C.rewards = nil
C.rewardsError = nil
local checkinRequestId
-- The newest reward snapshot's number (ECRewards stamps every rewards.state and claim reply): the
-- packets are reliable but unordered, so a claim reply can land after the tick push sent behind
-- it, and an older snapshot than the one shown is dropped. 0 on each login.
local rewardsSeq = 0
local function setRewards(args, state, err)
    local seq = tonumber(args.seq)
    if seq and seq <= rewardsSeq then return false end
    rewardsSeq = seq or rewardsSeq
    C.rewards, C.rewardsError = state, err
    return true
end
C.rewardsListeners = {}
function C.onRewards(fn) C.rewardsListeners[#C.rewardsListeners + 1] = fn end
C.viewListeners = {}
function C.onViews(fn) C.viewListeners[#C.viewListeners + 1] = fn end
local VIEW_SCOPES = { wallet = true, market = true, auction = true, wanted = true, mail = true, shop = true,
    transactions = true, audit = true, players = true, whitelist = true, leaderboard = true }
handlers["views.changed"] = function(args)
    for _, scope in ipairs(args.scopes or {}) do
        if VIEW_SCOPES[scope] then notify(C.viewListeners, "views", scope, args) end
    end
end

handlers["rewards.state"] = function(args)
    if args.ok == false or args.error ~= nil then
        if setRewards(args, nil, args.error or "data_unreadable") then
            notify(C.rewardsListeners, "rewards", "error", args)
        end
    elseif setRewards(args, args, nil) then
        notify(C.rewardsListeners, "rewards", "state", args)
    end
end

-- The answer to the claim in flight always ends it and says what was paid; the state it carries
-- only replaces an older one (setRewards).
handlers["rewards.checkin"] = function(args)
    if checkinRequestId == nil or args.requestId ~= checkinRequestId then return end
    checkinRequestId = nil
    EC.log("checkin ok=" .. tostring(args.ok) .. " error=" .. tostring(args.error) .. " amount=" .. tostring(args.amount) .. " balance=" .. tostring(args.balance))
    if type(args.state) == "table" then
        setRewards(args, args.state, nil)
    elseif args.stateError ~= nil or args.error == "data_unreadable" or args.error == "not_ready" then
        setRewards(args, nil, args.stateError or args.error)
    end
    if args.ok then
        local money = C.UI and C.UI.amountText or tostring
        C.toast(getText("IGUI_MinidoracatEconomy_Rewards_Granted", money(args.amount), C.currencyName(args.currency)))
    end
    notify(C.rewardsListeners, "rewards", "checkin", args)
end

handlers["milestone.granted"] = function(args)
    EC.log("milestone " .. tostring(args.index) .. " (" .. tostring(args.days) .. " days) +" .. tostring(args.amount))
    C.toast(getText("IGUI_MinidoracatEconomy_Rewards_MilestoneGranted", tostring(args.days), tostring(args.amount), C.currencyName(args.currency)))
    if C.rewards then C.requestRewards() end
    notify(C.rewardsListeners, "rewards", "milestone", args)
end

function C.requestRewards() send("rewards.state") end
function C.checkin()
    local state = C.rewards
    if not state then return end
    local requestId = C.newRequestId()
    checkinRequestId = requestId
    send("rewards.checkin", { day = state.day, rewardIndex = state.claimedCount + 1, requestId = requestId })
    return requestId
end

-- Parameterized reads use stable query keys and exact request ids; an old answer cannot
-- restore a different currency, page, or a snapshot revoked by a privacy-setting change.
local function pairQuery(first, second)
    return tostring(first) .. "\1" .. tostring(second)
end

C.leaderboard = nil
C.leaderboardError = nil
C.leaderboardListeners = {}
function C.onLeaderboard(fn) C.leaderboardListeners[#C.leaderboardListeners + 1] = fn end

local function leaderboardArgs(query)
    local kind, currency, season, page = string.match(query, "^(.-)\1(.-)\1(.-)\1(.*)$")
    return { kind = kind, currency = currency ~= "" and currency or nil,
        season = season ~= "" and season or nil, page = tonumber(page) }
end

leaderboardGate = snapshotRead("leaderboard", function(query)
    leaderboardSentGeneration = seasonGeneration
    return leaderboardArgs(query)
end, function(query, requestId)
    local args = leaderboardArgs(query)
    args.ok, args.error, args.requestId = false, "timeout", requestId
    handlers["leaderboard"](args)
end)

handlers["leaderboard"] = function(args)
    local query = leaderboardGate.sentQuery
    local generation = leaderboardSentGeneration
    if leaderboardGate:accept(args, query) ~= "ok" then return end
    local expected = leaderboardArgs(query)
    local matches = args.kind == expected.kind and args.currency == expected.currency and args.season == expected.season
    if expected.kind == "survival" then
        matches = matches and type(args.selectedSeason) == "table" and type(args.seasonState) == "table"
            and args.selectedSeason.id == (expected.season == "current" and args.seasonState.currentId or expected.season)
    end
    if args.ok == true and matches and type(args.entries) == "table" then
        C.leaderboard, C.leaderboardError = args, nil
        if type(args.seasonState) == "table" and generation == seasonGeneration then
            C.seasonState = args.seasonState
        end
        notify(C.leaderboardListeners, "leaderboard", "state", args)
    else
        if args.ok == true then
            args = { ok = false, error = "read_failed", kind = expected.kind, currency = expected.currency,
                season = expected.season, page = expected.page, requestId = args.requestId }
        end
        C.leaderboardError = args.error or "read_failed"
        if C.leaderboardError ~= "timeout" then C.leaderboard = nil end
        notify(C.leaderboardListeners, "leaderboard", "error", args)
    end
end

function C.requestLeaderboard(kind, currency, season, page)
    page = page or 1
    currency = (kind == "wealth" or kind == "spend") and currency or nil
    season = kind == "survival" and (season or "current") or nil
    C.leaderboardError = nil
    local query = tostring(kind) .. "\1" .. tostring(currency or "") .. "\1" .. tostring(season or "") .. "\1" .. tostring(page)
    askSnapshot(leaderboardGate, query)
    notify(C.leaderboardListeners, "leaderboard", "loading", { kind = kind, currency = currency, season = season, page = page })
end

function C.leaderboardBusy() return leaderboardGate:busy() end
function C.cancelLeaderboard() leaderboardGate:clear() end

handlers["seasons.changed"] = function(args)
    if type(args.seasonState) ~= "table" then return end
    seasonGeneration = seasonGeneration + 1
    C.seasonState = args.seasonState
    local query = leaderboardGate.query or leaderboardGate.sentQuery
    local selected = query and leaderboardArgs(query) or nil
    if selected and selected.kind == "survival" and selected.season == "current" then
        leaderboardGate:clear()
        if leaderboardGate.pending ~= nil then leaderboardGate.doneAt = EC.now() end
        leaderboardGate.pending, leaderboardGate.sentId = nil, nil
        leaderboardGate.query, leaderboardGate.settled = nil, true
    end
    if C.leaderboard and C.leaderboard.kind == "survival" and C.leaderboard.season == "current" then
        C.leaderboard, C.leaderboardError = nil, nil
    end
    notify(C.leaderboardListeners, "leaderboard", "seasons", args)
    notify(C.rewardsListeners, "rewards", "season", args)
    if args.warning == "publication_failed" then
        C.toast(getText("IGUI_MinidoracatEconomy_Season_PublicationFailed"))
    end
end

-- Wallet (server-authoritative view; ECWallet.lua). C.wallet = { balances, receipts, currencies }.
C.wallet = nil
C.walletListeners = {}
function C.onWallet(fn) C.walletListeners[#C.walletListeners + 1] = fn end


handlers["wallet.state"] = function(args)
    if args.requestId ~= nil and walletSnapshot:accept(args) == "stale" then return end
    C.wallet = args
    notify(C.walletListeners, "wallet", "state", args)
end

-- Balances arrive with the push; the receipt ring is refreshed with one extra round trip
-- (a player sees at most a few transactions per day, so the cost is irrelevant).
handlers["wallet.changed"] = function(args)
    if C.wallet then
        C.wallet.balances = args.balances or C.wallet.balances
        if args.frozen ~= nil and args.frozen ~= C.wallet.frozen then
            C.wallet.frozen = args.frozen
            C.toast(getText(args.frozen and "IGUI_MinidoracatEconomy_Toast_Frozen" or "IGUI_MinidoracatEconomy_Toast_Unfrozen"))
        end
    end
    notify(C.walletListeners, "wallet", "changed", args)
    C.requestWallet()
end

handlers["wallet.history"] = function(args)
    notify(C.walletListeners, "wallet", "history", args)
end

function C.requestWallet() askSnapshot(walletSnapshot) end
function C.requestHistory(month, requestId)
    requestId = requestId or C.newRequestId()
    send("wallet.history", { month = month, requestId = requestId })
    return requestId
end

-- ---------- player transfer ----------
-- Transport only: the wallet page's transfer dialog matches every reply against the requestId it
-- sent. transfer.info { requestId, ok, enabled, remote, atTerminal, feePercent, min, maxPerTx,
-- dailyLimit, sentToday, remainingToday? (nil = unlimited), readyAt? (ms), currencies };
-- transfer.recipients { requestId, query, items = { {username, online}, ... } };
-- wallet.transfer { requestId, ok, error?, to, currency, amount, fee, total, txId?, balance?,
-- sentToday?, remainingToday?, duplicate?, feeNow?, availableAt?, needed?, min?, max? }.
handlers["transfer.info"] = function(args)
    notify(C.walletListeners, "wallet", "transfer.info", args)
end

-- The candidate box (ECPlayerPicker) reads the shape admin.players / market.sellers answer in;
-- this command is its own context, so the reply is named for it here.
handlers["transfer.recipients"] = function(args)
    args.context, args.players = "transfer", args.items
    notify(C.walletListeners, "wallet", "transfer.recipients", args)
end

handlers["wallet.transfer"] = function(args)
    if args.ok then C.requestWallet() end
    notify(C.walletListeners, "wallet", "transfer", args)
end

-- Pushed to an online payee only: { from, currency, amount, memo?, txId, balance }. The wallet
-- push that comes with it repaints the balance; this is the toast, whatever page is open.
handlers["wallet.transferReceived"] = function(args)
    local money = C.UI and C.UI.amountText or tostring
    local memo = type(args.memo) == "string" and args.memo ~= "" and args.memo or nil
    local key = "IGUI_MinidoracatEconomy_Transfer_Received" .. (memo and "Memo" or "")
    C.toast(getText(key, tostring(args.from), money(args.amount), C.currencyName(args.currency), memo or ""))
    notify(C.walletListeners, "wallet", "transferReceived", args)
end

function C.requestTransferInfo(requestId) send("transfer.info", { requestId = requestId }) end
function C.requestTransferRecipients(query, requestId)
    send("transfer.recipients", { query = query, requestId = requestId })
end
function C.transfer(to, currency, amount, fee, memo, requestId)
    send("wallet.transfer", { to = to, currency = currency, amount = amount, fee = fee, memo = memo,
        requestId = requestId })
end

-- ---------- terminals / shop / mailbox (stage C) ----------

-- Terminal list from hello.ack and the `terminals` broadcast: { {id, x, y, z, kind}, ... }.
C.terminals = {}
C.terminalListeners = {}
function C.onTerminals(fn) C.terminalListeners[#C.terminalListeners + 1] = fn end

handlers["terminals"] = function(args)
    if type(args.list) == "table" then C.terminals = args.list end
    if args.remoteReadOnly ~= nil and C.session then C.session.remoteReadOnly = args.remoteReadOnly end
    for _, fn in ipairs(C.terminalListeners) do pcall(fn, C.terminals) end
end

function C.terminalAt(x, y, z)
    for _, t in ipairs(C.terminals or {}) do
        if t.x == x and t.y == y and t.z == z then return t end
    end
    return nil
end

-- Map ATMs the server has seen (ECAtmMap), from hello.ack and the `atms` push: flat
-- {x1, y1, z1, x2, ...} on the wire, kept as { {x, y, z, kind = "map_atm"}, ... }. Navigation
-- targets only: the trade gate never reads this list (EC.nearMapAtm asks the square).
C.mapAtms = {}
function C.setMapAtms(flat)
    if type(flat) ~= "table" then return end
    local list = {}
    for i = 1, #flat - 2, 3 do
        local x, y, z = flat[i], flat[i + 1], flat[i + 2]
        if type(x) == "number" and type(y) == "number" and type(z) == "number" then
            list[#list + 1] = { x = x, y = y, z = z, kind = "map_atm" }
        end
    end
    C.mapAtms = list
end
handlers["atms"] = function(args) C.setMapAtms(args.list) end

-- Client-side mirror of the server gate (ECTerminal.near) for enabling buttons; the server
-- re-checks every write. Chebyshev distance on the player's level, EC.TERMINAL_RANGE tiles.
function C.nearTerminal()
    local player = getPlayer()
    if not player then return false end
    local px, py, pz = player:getX(), player:getY(), math.floor(player:getZ())
    for _, t in ipairs(C.terminals or {}) do
        if t.z == pz and math.max(math.abs(px - t.x), math.abs(py - t.y)) <= EC.TERMINAL_RANGE then return true end
    end
    return EC.nearMapAtm(player)
end

function C.registerTerminal(x, y, z, kind, requestId) send("terminal.register", { x = x, y = y, z = z, kind = kind or "atm", requestId = requestId }) end
function C.unregisterTerminal(id, requestId) send("terminal.unregister", { id = id, requestId = requestId }) end
function C.demolishTerminal(x, y, z, requestId) send("terminal.demolish", { x = x, y = y, z = z, requestId = requestId }) end

-- Shop snapshots carry per-SKU prices[currency], a shared unit quota, and per-currency buyback
-- budgets. Every transaction names its currency; there is no page-level settlement currency.
-- A read the server refused (ok = false: reply_too_large) is not an empty shop: the snapshot on
-- screen stays and C.shopError holds the code until the next good read (listeners get "error").
C.shop = nil
C.shopError = nil
C.shopListeners = {}
function C.onShop(fn) C.shopListeners[#C.shopListeners + 1] = fn end
C.onShop(function(kind)
    if kind == "list" or kind == "slots" or kind == "stock" then shopStateChanged() end
end)

-- MinidoracatEconomy.v1.Client.getShopItem (docs/entitlements-api.md): how one item stands in the
-- shop for this player, read from the snapshot already held; nothing is sent. Several rows may
-- sell the same item: the best one answers.
local SHOP_STATE_RANK = { missing = 1, stopped = 2, sold_out = 3, limit_reached = 4, on_sale = 5 }
local shopIndex, shopIndexed    -- item -> rows, of the items table shopIndexed

-- One row's state, and with a price a player can see: the quote, its currency (the first open one in
-- the server's order) and the shares left (nil without a limit).
local function shopRowState(row)
    if row.missing then return "missing" end
    if row.enabled == false then return "stopped" end
    for _, cur in ipairs(C.currencies or {}) do
        local quote = cur.marketUnit == true and cur.enabled ~= false and row.prices and row.prices[cur.id]
        if quote and quote.enabled ~= false then
            local left, each = tonumber(row.remaining), tonumber(row.perPlayerCap) or 0
            local own = each > 0 and math.max(0, each - (tonumber(row.mine) or 0)) or nil
            if own == 0 then return "limit_reached", quote, cur.id, 0 end
            if left and left <= 0 then
                return row.dailyCapScope == "global" and "sold_out" or "limit_reached", quote, cur.id, 0
            end
            return "on_sale", quote, cur.id, own and math.min(own, left or own) or left
        end
    end
    return "stopped"
end

local function shopItem(fullType)
    if type(fullType) ~= "string" or fullType == "" then return nil, "invalid_args" end
    local out, shop = { state = "unknown", item = fullType }, C.shop
    -- revision "0": the server could not read its catalog since it started
    if shop == nil or shop.revision == "0" then return out end
    if shopIndexed ~= shop.items then
        local index = {}
        for _, row in ipairs(shop.items) do
            local key = row.item
            -- a hand-written row may leave the module out; what it sells has a full name
            if not string.find(key, ".", 1, true) then
                local script, failed = EC.itemScript(key)
                if failed then return out end      -- nobody can say which item that row is: asked again next time
                key = script and script:getFullName() or key
            end
            index[key] = index[key] or {}
            table.insert(index[key], row)
        end
        shopIndex, shopIndexed = index, shop.items
    end
    out.state = "unlisted"
    for _, row in ipairs(shopIndex[fullType] or {}) do
        local state, quote, currency, remaining = shopRowState(row)
        if SHOP_STATE_RANK[state] > (SHOP_STATE_RANK[out.state] or 0) then
            out = { state = state, item = fullType, id = row.id, remaining = remaining, currency = currency,
                price = quote and quote.price, qty = quote and row.qty, currencyName = quote and C.currencyName(currency) }
        end
    end
    return out
end

-- shopSeq dates the last full list. through advances on deltas without replacing that list.
local function latestShopSeq(shop)
    return math.max(shop.shopSeq or 0, shop.through or 0)
end

local function deltaBase(args)
    local shop = C.shop
    if shop and args.shopSeq and args.shopSeq <= latestShopSeq(shop) then return nil end
    if not shop or shop.revision ~= args.revision or (args.through and args.through ~= shop.through) then
        -- Another product or a day reset may have changed in the gap. Keep the current base.
        C.requestShop()
        return nil
    end
    if args.shopSeq then shop.through = args.shopSeq end
    return shop
end

handlers["shop.list"] = function(args)
    -- Catalog revisions are shared, but allowances on a pushed list belong to one wallet.
    if args.requestId ~= nil and shopSnapshot:accept(args) == "stale" then return end
    if args.account and (not C.session or args.account ~= C.session.account) then return end
    if args.ok == false then
        C.shopError = tostring(args.error or "unknown")
        notify(C.shopListeners, "shop", "error", args)
        return
    end
    local shop = C.shop
    if args.shopSeq and shop and args.shopSeq <= (shop.shopSeq or 0) then return end
    if args.through and ((shop and args.through < (shop.through or 0))
        or (C.session and args.through < (C.session.shopThrough or 0))) then
        -- A delta overtook this read. Its private balances still need a fresh full answer.
        C.requestShop()
        return
    end
    C.shopError = nil
    C.shop = args
    setUnclaimed(args)
    notify(C.shopListeners, "shop", "list", args)
end
handlers["shop.slots"] = function(args)
    local shop = deltaBase(args)
    if not shop then return end
    local changed = {}
    for _, row in ipairs(args.items) do changed[row.id] = row end
    for _, item in ipairs(shop.items) do
        local row = changed[item.id]
        -- one row carries either direction or both, told apart by the state each one brings
        if row and row.bs then
            item.buybackRemaining, item.bs, item.slotSeq = row.buybackRemaining, row.bs, args.shopSeq
        end
        if row and row.rs then item.remaining, item.rs = row.remaining, row.rs end
    end
    shop.nowMinute = args.nowMinute
    notify(C.shopListeners, "shop", "slots", shop)
end
handlers["shop.stock"] = function(args)
    local shop = deltaBase(args)
    if not shop then return end
    for _, item in ipairs(shop.items or {}) do
        if item.id == args.id then
            item.remaining = args.remaining
            if args.mine then item.mine = args.mine end      -- sent to the wallet that bought, on every login
            notify(C.shopListeners, "shop", "stock", args)
            return
        end
    end
end

-- Restock notices: one toast per half hour at most, naming everything that arrived since the last.
-- Names wait here until then and are checked against the catalog as it stands when they are shown,
-- so a row that sold out, left the shelf or reached this account's own limit meanwhile stays out.
local RESTOCK_GAP_MS = 30 * 60000
local restocked, restockThrough, restockNextAt = nil, 0, 0

local function restockWanted(item)
    if not restocked[item.id] or not item.rs or item.enabled == false or (tonumber(item.remaining) or 0) < 1 then return false end
    local each = tonumber(item.perPlayerCap) or 0
    if each > 0 and (tonumber(item.mine) or 0) >= each then return false end
    for id, quote in pairs(item.prices or {}) do
        local cur = C.currency(id)
        if quote.enabled ~= false and tonumber(quote.price) and cur and cur.enabled ~= false then return true end
    end
    return false
end

local function restockPump()
    local shop, now = C.shop, EC.now()
    -- a notice may overtake the restock it speaks of (deltaBase asks for whatever got lost)
    if now < restockNextAt or not shop or latestShopSeq(shop) < restockThrough then return end
    -- a list still on its way may say this wallet already has its share
    shopSnapshot:pump(true)
    if shopSnapshot:busy() then return end
    Events.OnTick.Remove(restockPump)
    local names = {}
    if C.option("ShopRestockNotice") ~= false and EC.Options.restockNotice() then
        for _, item in ipairs(shop.items or {}) do
            if restockWanted(item) then names[#names + 1] = item.name or C.itemLabel(item.item) end
        end
    end
    restocked = nil
    if #names == 0 then return end
    restockNextAt = now + RESTOCK_GAP_MS
    if #names > 2 then
        C.toast(getText("IGUI_MinidoracatEconomy_Shop_RestockedMany", names[1], names[2], tostring(#names)))
    elseif #names == 2 then
        C.toast(getText("IGUI_MinidoracatEconomy_Shop_RestockedTwo", names[1], names[2]))
    else
        C.toast(getText("IGUI_MinidoracatEconomy_Shop_RestockedOne", names[1]))
    end
end

local function dropRestocks()
    if restocked then Events.OnTick.Remove(restockPump) end
    restocked, restockThrough, restockNextAt = nil, 0, 0
end

handlers["shop.restocked"] = function(args)
    if not C.session or args.account ~= C.session.account then return end
    if not restocked then
        restocked = {}
        Events.OnTick.Add(restockPump)
    end
    for _, id in ipairs(args.ids) do restocked[id] = true end
    restockThrough = math.max(restockThrough, args.through or 0)
end

-- Reply of one purchase: { ok, error?, requestId, txId?, item, qty, total, currency, delivered,
-- deliveryError?, deliveredQty, remainingQty, childMailId?, balance, revision,
-- used?, remaining?, mine?, unclaimed }. Qty fields count pieces; used/remaining/mine count shares.
-- The catalog refresh below owns the snapshot; purchase replies do not patch it.
handlers["shop.buy"] = function(args)
    setUnclaimed(args)
    if args.ok then C.requestWallet() end
    notify(C.shopListeners, "shop", "buy", args)
    C.requestShop()
end

-- Buyback (stage G). shop.candidates: { ok, id, item, itemIds, count, unitQty, bidPrice, revision,
-- buyback = { enabled, accountRemaining, serverRemaining, skuRemaining? } }; shop.sell: { ok, error?,
-- requestId, txId?, item, qty, count, total, currency, balance, revision, buyback }.
local function sellCandidatesArgs(query)
    local id, currency = string.match(query, "^(.-)\1(.*)$")
    return { id = id, currency = currency }
end

local sellCandidatesGate = snapshotRead("shop.candidates", sellCandidatesArgs, function(query, requestId)
    local args = sellCandidatesArgs(query)
    args.ok, args.error, args.requestId = false, "timeout", requestId
    handlers["shop.candidates"](args)
end)

-- A list includes every quote, but a release only affects the products it names.
local function quoteSuperseded(args)
    local shop, seq = C.shop, args.shopSeq
    if not shop or not seq or seq >= latestShopSeq(shop) then return false end
    if seq < (shop.shopSeq or 0) then return true end
    for _, item in ipairs(shop.items) do
        if item.id == args.id then return seq < (item.slotSeq or 0) end
    end
    return false
end

handlers["shop.candidates"] = function(args)
    local query = sellCandidatesGate.sentQuery
    if sellCandidatesGate:accept(args, query) ~= "ok" or not sellCandidatesGate.query then return end
    local expected = sellCandidatesArgs(query)
    if args.ok == true and (args.id ~= expected.id or args.currency ~= expected.currency) then
        args = { ok = false, error = "read_failed", id = expected.id,
            currency = expected.currency, requestId = args.requestId }
    elseif quoteSuperseded(args) then
        -- Keep the backpack and allowances from a single read, but not a superseded batch.
        askSnapshot(sellCandidatesGate, query)
        return
    end
    notify(C.shopListeners, "shop", "candidates", args)
end

handlers["shop.sell"] = function(args)
    if args.ok then C.requestWallet() end
    notify(C.shopListeners, "shop", "sell", args)
    C.requestShop()
end

-- An external deposit landed while this player is online: { orderId, currency, amount, points,
-- source, sourceName }. The wallet push that comes with it repaints the balance; this is only the
-- toast. The name rides along so the toast does not depend on the cached source table.
handlers["exchange.notice"] = function(args)
    local money = C.UI and C.UI.amountText or tostring
    local source = type(args.sourceName) == "string" and args.sourceName ~= "" and args.sourceName
        or C.exchangeSourceName(args.source or EC.EXCHANGE_SOURCE_DEFAULT)
    C.toast(getText("IGUI_MinidoracatEconomy_Exchange_Notice_deposited", source, money(args.amount), C.currencyName(args.currency),
        money(math.floor(tonumber(args.points) or 0))))
end

function C.requestShop()
    -- Until hello identifies the wallet, even a successful reply would be discarded.
    if C.session then askSnapshot(shopSnapshot) end
end
function C.buy(id, count, currency, revision, requestId, acceptMail)
    send("shop.buy", { id = id, count = count, currency = currency, revision = revision, requestId = requestId, acceptMail = acceptMail })
end
function C.sell(id, itemIds, currency, revision, requestId)
    send("shop.sell", { id = id, itemIds = itemIds, currency = currency, revision = revision, requestId = requestId })
end
function C.requestSellCandidates(id, currency)
    askSnapshot(sellCandidatesGate, pairQuery(id, currency))
end
function C.cancelSellCandidates()
    sellCandidatesGate:clear()
    sellCandidatesGate.query = nil   -- settle the in-flight read, but never retry it for a closed dialog
end

-- Mailbox: { entries = { {id, kind, item, qty, price, currency, seller?, txId, at}, ... }, unclaimed,
-- atTerminal }. `seller` is the account on the other side of a real trade, written by the server
-- from its own record of the deal; a shop purchase, a return and every letter written before the
-- field simply have none.
C.mail = nil
C.mailListeners = {}
function C.onMail(fn) C.mailListeners[#C.mailListeners + 1] = fn end


handlers["mail.list"] = function(args)
    if args.requestId ~= nil and mailSnapshot:accept(args) == "stale" then return end
    C.mail = args
    setUnclaimed(args)
    notify(C.mailListeners, "mail", "list", args)
end

-- Reply of one claim: { ok, error?, requestId, mailId, item, qty, deliveredQty?, remainingQty?,
-- childMailId?, unitWeight?, freeCapacity?, capacity?, needWeight?, entries, unclaimed }. A claim
-- that only settled part of the letter (the room took only that many whole units, or a take-back
-- failed) answers ok=false with error='delivery_partial': deliveredQty went into the backpack and
-- remainingQty stayed in the letter, which is still there to be claimed again.
handlers["mail.claim"] = function(args)
    setUnclaimed(args)
    if C.mail then
        C.mail.entries = args.entries or C.mail.entries
        C.mail.unclaimed = args.unclaimed or C.mail.unclaimed
        C.mail.usage = args.usage or C.mail.usage
    end
    notify(C.mailListeners, "mail", "claim", args)
end
handlers["mail.claimAll"] = function(args)
    setUnclaimed(args)
    if C.mail then
        C.mail.entries = args.entries or C.mail.entries
        C.mail.unclaimed = args.unclaimed or C.mail.unclaimed
        C.mail.usage = args.usage or C.mail.usage
    end
    notify(C.mailListeners, "mail", "claimAll", args)
end

-- The mark a claim leaves in the character's save (ECRecovery anchorClaim), on this side too: the client sends its copy
-- of the character's data back whole. The main seat's own, whichever seat is current.
handlers["mail.mark"] = function(args)
    local player = getSpecificPlayer(0)
    if not player then return end
    local data = player:getModData()
    local own = type(data[EC.PLAYER_MODDATA_KEY]) == "table" and data[EC.PLAYER_MODDATA_KEY] or {}
    if type(own.marks) ~= "table" then own.marks = {} end
    own.marks[args.mark] = true
    data[EC.PLAYER_MODDATA_KEY] = own
end

function C.requestMail() askSnapshot(mailSnapshot) end
function C.claimMail(mailId, requestId) send("mail.claim", { mailId = mailId, requestId = requestId }) end
function C.claimMailBatch(mailIds, requestId)
    send("mail.claimAll", { mailIds = mailIds, requestId = requestId })
end

-- ---------- recovery (asset conservation) ----------
-- Units the server is holding back because it cannot prove where they came from: they are
-- neither handed over nor written off until an admin has reconciled them, and the evidence is
-- kept either way. The server pushes the count when the player logs in and whenever it moves
-- (recovery.status { held }). This is a read for the player, so it is worded once per new
-- number -- never per frame, and never again for a number that has not changed. A held count of
-- zero says nothing at all: there is nothing waiting.
C.recoveryHeld = 0

handlers["recovery.status"] = function(args)
    local n = tonumber(args.held)
    if n == nil then return end
    n = math.max(0, math.floor(n))
    local previous = C.recoveryHeld
    C.recoveryHeld = n
    if n > 0 and n ~= previous then
        C.toast(getText("IGUI_MinidoracatEconomy_Recovery_Held", tostring(n)))
    end
end

-- The server took back a copy an older save brought back (it had already been listed, auctioned
-- or sold, possibly by someone else) and wrote it into the market history: { item, qty }.
handlers["recovery.reclaimed"] = function(args)
    local qty = math.max(1, math.floor(tonumber(args.qty) or 1))
    C.toast(getText("IGUI_MinidoracatEconomy_Recovery_Reclaimed", C.itemLabel(args.item), tostring(qty)))
end

-- An administrator mailed one of those back: { item, qty, unclaimed }.
handlers["recovery.restored"] = function(args)
    setUnclaimed(args)
    local qty = math.max(1, math.floor(tonumber(args.qty) or 1))
    C.toast(getText("IGUI_MinidoracatEconomy_Recovery_Restored", C.itemLabel(args.item), tostring(qty)))
end

-- What became of the items a write produced, worded for a toast. The outcome is a delivery code
-- (`deliveryError` next to a purchase's `delivered = false`, or the `error` of a claim, which is
-- itself the outcome); any other code is not a delivery answer and is left to the caller's own
-- error space. The counts are items and the mailbox figure is letters still waiting, so a
-- partial hand-over never reads as "the whole thing failed" and a parked one never as "all
-- claimed". deliveredQty = nil means the server could not confirm a count, and an unknown is
-- never worded as zero. When the room decided it, the server's own numbers say what to free:
-- backpack_full names the unit weight, the room left and what one more unit needs (or that no
-- backpack of this character can ever hold it), delivery_partial what the rest of the letter
-- needs, and a purchase refused as unit_too_heavy the unit weight against the empty capacity.
-- This lives in the transport because the auction notice has to toast without any page open.
local DELIVERY_CODES = { mailbox = true, backpack_full = true, delivery_failed = true, delivery_partial = true,
    unit_too_heavy = true, hands_full = true }

-- A weight as the player reads it (one decimal, like the buy dialog). `round` = "up" for an
-- amount to free (never shown smaller than the server asked for), "down" for room left (never
-- shown larger than there is, so "weight - room = what to free" adds up on screen), nil = nearest.
function C.weightText(value, ...)
    local round = ...
    local v = tonumber(value) or 0
    if round == "up" then v = math.ceil(v * 10 - 1e-6) / 10
    elseif round == "down" then v = math.floor(v * 10 + 1e-6) / 10 end
    return string.format("%.1f", v)
end

function C.deliveryText(args)
    if type(args) ~= "table" then return nil end
    local code = args.deliveryError
    if code == nil and args.ok ~= true then code = args.error end
    if code == nil and args.delivered == false then code = "mailbox" end
    if type(code) ~= "string" or DELIVERY_CODES[code] ~= true then return nil end
    local key = "IGUI_MinidoracatEconomy_"
    local left = tostring(math.max(0, math.floor(tonumber(args.unclaimed) or C.unclaimed or 0)))
    local done = tonumber(args.deliveredQty)
    local unit, free, cap, need = tonumber(args.unitWeight), tonumber(args.freeCapacity),
        tonumber(args.capacity), tonumber(args.needWeight)
    if code == "unit_too_heavy" then
        return getText(key .. "Delivery_TooHeavyBuy", C.weightText(unit), C.weightText(cap))
    end
    -- a heavy item goes into both hands, one per claim, whatever the backpack holds (ECMailbox
    -- deliver): the weights do not apply, the hands do
    if code == "hands_full" then return getText(key .. "Delivery_HandsFull", left) end
    if code == "delivery_partial" and args.heavy == true then
        return getText(key .. "Delivery_HeavyPartial", tostring(math.floor(done or 0)),
            tostring(math.floor(tonumber(args.remainingQty) or 0)), left)
    end
    if code == "delivery_partial" then
        local text = getText(key .. "Delivery_Partial", tostring(math.floor(done or 0)),
            tostring(math.floor(tonumber(args.remainingQty) or 0)), left)
        if need ~= nil and need > 0 then
            text = text .. getText(key .. "Text_SentenceSep") .. getText(key .. "Delivery_FreeToFinish", C.weightText(need, "up"))
        end
        return text
    end
    if code == "delivery_failed" then
        return getText(key .. "Delivery_Failed", getText(key .. "Shop_Error_delivery_failed"), left)
    end
    if code == "backpack_full" and unit ~= nil and cap ~= nil and unit > cap then
        return getText(key .. "Delivery_TooHeavy", C.weightText(unit), C.weightText(cap))
    end
    if code == "backpack_full" and unit ~= nil and free ~= nil and need ~= nil then
        return getText(key .. "Delivery_NoRoom", C.weightText(unit), C.weightText(free, "down"), C.weightText(need, "up"), left)
    end
    return getText(key .. "Shop_Parked", left)
end

local function finiteWeight(value)
    return type(value) == "number" and value >= 0 and value < math.huge
end

-- Whether this item type is carried in both hands (vanilla's isForceDropHeavyItem: generators,
-- base:heavyitem; InventoryItem.java:534-540). The script alone does not say it for every case
-- (the type name decides for "Generator"), so one throwaway copy per type answers, cached.
local heavyTypes = {}
function C.isHeavyType(fullType)
    if type(fullType) ~= "string" then return false end
    local known = heavyTypes[fullType]
    if known ~= nil then return known end
    local ok, heavy = pcall(function() return instanceItem(fullType):isForceDropHeavyItem() end)
    heavyTypes[fullType] = ok and heavy == true
    return heavyTypes[fullType]
end

-- Preview only: encumbrance is not the hard container capacity. The server prepares the real
-- items and checks again before debit (ItemContainer.java:195-237, 2247-2270).
function C.deliveryPreview(fullType, qty, unitWeight)
    local out = { known = false, qty = qty }
    if not finiteWeight(qty) or qty < 1 or qty ~= math.floor(qty) then return out end
    -- a heavy item is handed over into both hands, one per claim, and never by backpack room
    -- (ECMailbox M.prepare): a second unit, or hands already on one, means the mailbox
    if C.isHeavyType(fullType) then
        local busy = false
        pcall(function()
            local player = getPlayer()
            local a, b = player:getPrimaryHandItem(), player:getSecondaryHandItem()
            busy = (a ~= nil and a:isForceDropHeavyItem()) or (b ~= nil and b:isForceDropHeavyItem())
        end)
        out.known, out.heavy, out.handsBusy = true, true, busy
        out.fitQty = busy and 0 or 1
        out.willMail = busy or qty > 1
        return out
    end
    if unitWeight == nil then
        local ok, value = pcall(function()
            local script = ScriptManager.instance:FindItem(fullType)
            return script and script:getActualWeight()
        end)
        if ok then unitWeight = value end
    end
    if not finiteWeight(unitWeight) or not finiteWeight(qty * unitWeight) then return out end
    local player = getPlayer()
    if not player then return out end
    local ok, capacity, weight, limit, fits = pcall(function()
        local inv = player:getInventory()
        return inv:getEffectiveCapacity(player), inv:getCapacityWeight(), inv:getMaxWeight(),
            inv:hasRoomFor(player, qty * unitWeight)
    end)
    if not ok or not finiteWeight(capacity) or not finiteWeight(weight)
        or not finiteWeight(limit) or type(fits) ~= "boolean" then return out end
    out.known, out.totalWeight = true, qty * unitWeight
    out.freeCapacity, out.carriedWeight, out.encumbranceLimit = math.max(0, capacity - weight), weight, limit
    out.fitQty = weight <= capacity and (unitWeight == 0 and qty or math.min(qty, math.floor(out.freeCapacity / unitWeight))) or 0
    out.willMail = not fits
    return out
end

-- ---------- market (stage D) ----------

-- Browse page: { page, pages, total, items = { {id, seller, item, name, category, price, at,
-- expiresAt, state? (ECCodec Codec.preview)}, ... }, categories, currency, sort, category,
-- query, mine, maxListings, feePercent, taxPercent, priceMin, priceMax, listingDays, atTerminal }.
C.market = nil
-- Own listings: { items = { view... (qty >= 1) }, maxListings, atTerminal }.
C.myListings = nil
-- Backpack candidates: { items = { {itemId, itemIds = {...}, count, item, ok, reason?,
-- state? (Codec.preview), category?}, ... }, atTerminal, feePercent, priceMin, priceMax, mine,
-- maxListings }. One row per item state: `itemIds` holds every stacked item the server merged
-- into it and `count` is how many (the picker lists a lot, not a single item).
C.candidates = nil
-- Own market history (market.history / admin.marketHistory reply): { username, entries =
-- { {kind, listingId, item, qty, price, fee?, tax?, currency?, other?, reason?, admin?, ts,
-- epoch, seq, rolledBack}, ... } (oldest first), total, truncated, error? }.
C.marketHistory = nil
C.marketListeners = {}
function C.onMarket(fn) C.marketListeners[#C.marketListeners + 1] = fn end


-- ---------- listing requests ----------
-- The listing entry reads the latest market.browse, market.candidates or listing.requests reply.
-- market.whitelist may refresh enabled, requireApproval and error without touching pending,
-- ruleRev, error?, mineCount, supportCount, unread }. nil, `enabled` false, `requireApproval`
-- false (review off: those items list directly) or an `error` closes new requests and support.
C.listingInfo = nil
C.listingListeners = {}
-- fn(kind, args): kind "player" (listing.requests reply), "admin" (admin.requests reply) or
-- "changed" (listing.changed: some case moved, an open view reads again). Each view matches the
-- requestId it sent itself.
function C.onListing(fn) C.listingListeners[#C.listingListeners + 1] = fn end

-- listing.requests is one command for reads and writes, and the server drops a second one from
-- the same login inside its window without a reply. Its one slot lives here, not in a dialog: a
-- dialog closed and opened again (or a second one) waits for the command the first one sent.
-- One in flight, the next LISTING_GAP_MS after the answer (or after LISTING_TIMEOUT_MS without one).
local LISTING_GAP_MS, LISTING_TIMEOUT_MS = 650, 8000
local listingSlot = {}         -- { id = requestId in flight, at = its send, doneAt }
-- Request ids up to this counter belong to an account this client has left (clearAccount).
local listingRetired = 0
local function listingRetiredId(id)
    local seq = type(id) == "string" and string.match(id, "%-(%d+)$") or nil
    return seq ~= nil and tonumber(seq) <= listingRetired
end

-- Whether a player listing.requests may go out now (frees a slot whose answer never came).
function C.listingReady()
    local slot, now = listingSlot, EC.now()
    if slot.id ~= nil and now - slot.at > LISTING_TIMEOUT_MS then slot.id, slot.doneAt = nil, now end
    return slot.id == nil and (slot.doneAt == nil or now - slot.doneAt >= LISTING_GAP_MS)
end
-- The player command `requestId` is still waiting for its answer.
function C.listingInFlight(requestId) return requestId ~= nil and listingSlot.id == requestId end

-- args go out as given (requestId included); `admin` picks the admin command, which keeps its own
-- pacing (ECAdminRequests). A player command while the slot is taken is not sent: false.
function C.listingRequest(args, admin)
    if not admin then
        if not C.listingReady() then return false end
        listingSlot.id, listingSlot.at = args.requestId, EC.now()
    end
    send(admin and "admin.requests" or "listing.requests", args)
    return true
end
-- New requests and support: only while the server takes them and still reviews them.
function C.listingOpen()
    local info = C.listingInfo
    return info ~= nil and info.enabled == true and info.requireApproval ~= false and info.error == nil
end
-- Review switched off by the server (said explicitly, never assumed from a missing field).
function C.listingExempt()
    local info = C.listingInfo
    return info ~= nil and info.requireApproval == false and info.error == nil
end
-- The way in to the player's own cases: while open, and after it closed too for a player with an
-- unread result, an open request or a support to look at (or withdraw). Never on a server that
-- has had none of them.
function C.listingVisible()
    local info = C.listingInfo
    if info == nil or info.error ~= nil then return false end
    return C.listingOpen() or (tonumber(info.unread) or 0) > 0 or (tonumber(info.mineCount) or 0) > 0
        or (tonumber(info.supportCount) or 0) > 0
end

-- A result the player took part in is told once, when the unread count grows. An answer to a
-- request of an account this client has left says nothing about the current one.
local function noteListing(info, requestId)
    if listingRetiredId(requestId) then return end
    local was = tonumber(C.listingInfo and C.listingInfo.unread) or 0
    C.listingInfo = type(info) == "table" and info or nil
    local unread = tonumber(C.listingInfo and C.listingInfo.unread) or 0
    if C.listingVisible() and unread > was then
        C.toast(getText("IGUI_MinidoracatEconomy_Request_NewToast", tostring(unread)))
    end
end

handlers["listing.requests"] = function(args)
    if args.requestId ~= nil and args.requestId == listingSlot.id then listingSlot.id, listingSlot.doneAt = nil, EC.now() end
    if listingRetiredId(args.requestId) then return end
    -- a refusal without data (no permission) leaves the entry as it was
    if args.enabled ~= nil then
        noteListing({ enabled = args.enabled, requireApproval = args.requireApproval, pending = args.pending,
            ruleRev = args.ruleRev, error = args.error == "read_failed" and args.error or nil, mineCount = args.mineCount,
            supportCount = args.supportCount, unread = args.unread }, args.requestId)
    end
    notify(C.listingListeners, "listing", "player", args)
end
handlers["admin.requests"] = function(args) notify(C.listingListeners, "listing", "admin", args) end
handlers["listing.changed"] = function(args) notify(C.listingListeners, "listing", "changed", args) end

handlers["market.browse"] = function(args)
    noteListing(args.requests, args.requestId)
    notify(C.marketListeners, "market", "browse", args)
end

-- The own listings follow the shop's rule: a refused read keeps C.myListings and sets
-- C.myListingsError (the page shows it with a retry), the next good read clears it.
handlers["market.mine"] = function(args)
    if args.requestId ~= nil and listingsSnapshot:accept(args) == "stale" then return end
    if args.ok == false then
        C.myListingsError = tostring(args.error or "unknown")
    else
        C.myListingsError = nil
        C.myListings = args
    end
    notify(C.marketListeners, "market", "mine", args)
end

handlers["market.candidates"] = function(args)
    noteListing(args.requests, args.requestId)
    C.candidates = args
    notify(C.marketListeners, "market", "candidates", args)
end

-- market.list reply: { ok, error?, requestId, listingId?, qty?, fee?, expiresAt?,
-- mine (own listings), min?, max?, modDataKey? }
handlers["market.list"] = function(args)
    if type(args.mine) == "table" then
        C.myListings = C.myListings or {}
        C.myListings.items = args.mine
    end
    if args.ok then C.requestWallet() end
    notify(C.marketListeners, "market", "list", args)
end

-- market.buy reply: { ok, error?, requestId, txId?, listingId, item, price, tax, delivered,
-- deliveryError?, deliveredQty, remainingQty, childMailId?, balance, unclaimed }
handlers["market.buy"] = function(args)
    setUnclaimed(args)
    if args.ok then C.requestWallet() end
    notify(C.marketListeners, "market", "buy", args)
end

-- market.cancel reply: { ok, error?, requestId, listingId, mailId?, delivered, deliveryError?,
-- deliveredQty, remainingQty, childMailId?, mine, unclaimed }
handlers["market.cancel"] = function(args)
    setUnclaimed(args)
    if type(args.mine) == "table" then
        C.myListings = C.myListings or {}
        C.myListings.items = args.mine
    end
    notify(C.marketListeners, "market", "cancel", args)
end

-- market.history reply: the player's own ring (oldest first). Transport only -- the page's read
-- gate decides whether this answer is still the question it is asking, and the page writes
-- C.marketHistory itself once it has accepted it. A refusal never becomes a snapshot.
handlers["market.history"] = function(args)
    notify(C.marketListeners, "market", "history", args)
end

-- The server pushes this to an online seller when their listing left the market, and to both
-- sides of an auction (stage F): { kind = "sold"|"delisted"|"expired"|"auction_bid"|
-- "auction_outbid"|"auction_sold"|"auction_won"|"auction_unsold"|"auction_cancelled"|
-- "auction_refund", listingId?, auctionId?, item, qty, price, tax?, currency?, buyer?, bidder?,
-- reason?, mailId?, delivered?, deliveryError?, deliveredQty?, remainingQty?,
-- unclaimed }; and to both sides of a buy order: wanted_filled / wanted_expired / wanted_cancelled
-- (the buyer), wanted_offer (the buyer: a seller asks for more), wanted_raised (the sellers whose
-- asking price the buyer just met), with { orderId, item, qty, price?, currency?, payItem?,
-- payQty?, from?, memo?, remainingQty?, reason?, kinds? }. The toast has to fire without any page being
-- open, so it lives here.
-- %3 of the message: a sale nets the tax off, a cancellation names its reason, every auction
-- money line is the amount that moved; auction_unsold uses two parameters only. An `error` on
-- auction_unsold / auction_refund means there was a bid and the sale was refused: it has sentences
-- of its own, and never shows the code.
-- A won auction is claimed for the winner before this notice is sampled, so the second line
-- says how many items actually reached the backpack and how many letters are still waiting.
handlers["market.notice"] = function(args)
    setUnclaimed(args)
    local kind = tostring(args.kind or "")
    local money = C.UI and C.UI.amountText or tostring
    local currency = args.currency ~= nil and C.currencyName(args.currency)
        or getText("IGUI_MinidoracatEconomy_Market_CurrencyUnknown")
    local third = ""
    if kind == "sold" or kind == "auction_sold" then
        local price, tax = tonumber(args.price), tonumber(args.tax)
        third = price and tax and (money(price - tax) .. " " .. currency) or "-"
    elseif kind == "delisted" or kind == "auction_cancelled" or kind == "wanted_cancelled" then
        third = (type(args.reason) == "string" and args.reason ~= "") and args.reason or "-"
    elseif kind == "auction_bid" or kind == "auction_outbid" or kind == "auction_won"
        or kind == "auction_refund" or kind == "wanted_offer" or kind == "wanted_raised" then
        local price = tonumber(args.price)
        third = price and (money(price) .. " " .. currency) or "-"
    elseif kind == "wanted_filled" then
        -- what the buyer paid for it: coins, or items of the order's item option
        local price, payQty = tonumber(args.price), tonumber(args.payQty)
        if price then
            third = money(price) .. " " .. currency
        elseif payQty and type(args.payItem) == "string" then
            third = getText("IGUI_MinidoracatEconomy_Card_ItemQty", C.itemLabel(args.payItem), tostring(payQty))
        else
            third = "-"
        end
    end
    -- %4 / %5 of a buy-order notice: the other account and the units still wanted
    local from = type(args.from) == "string" and args.from or "-"
    local remaining = tostring(math.max(0, math.floor(tonumber(args.remainingQty) or 0)))
    -- a delivery names the type that was handed over; a notice about the whole order names its
    -- main item and, on an order of several types, how many it takes
    local name = kind == "wanted_filled" and C.itemLabel(args.item) or C.wantedName(args.item, args.kinds)
    -- the args go in the one lookup: probing the key bare makes the engine warn about %1
    local key = kind
    if args.error ~= nil and (kind == "auction_unsold" or kind == "auction_refund") then
        key = kind == "auction_unsold" and args.error == "item_unavailable" and "auction_unsold_missing" or kind .. "_failed"
    end
    local text = getTextOrNull("IGUI_MinidoracatEconomy_Market_Notice_" .. key, name,
        tostring(math.max(1, math.floor(tonumber(args.qty) or 1))), third, from, remaining)
    if text then
        -- a seller's note to the buyer is shown as written: it is the player's own words
        if kind == "wanted_offer" and type(args.memo) == "string" and args.memo ~= "" then
            text = text .. "\n" .. getText("IGUI_MinidoracatEconomy_Wanted_MemoLine", args.memo)
        end
        C.toast(text)
        local note = C.deliveryText(args)
        if note then C.toast(note) end
    end
    notify(C.marketListeners, "market", "notice", args)
end

-- A settings change also refreshes the entry in Mine and History, without losing the player's counts.
handlers["market.whitelist"] = function(args)
    if args.enabled ~= nil then
        local info = C.listingInfo or {}
        info.enabled, info.requireApproval, info.error = args.enabled, args.requireApproval, args.error
        C.listingInfo = info
    end
    notify(C.marketListeners, "market", "whitelist", args)
end

-- market.sellers reply: { ok, error?, query, context, requestId, players = { {username, online},
-- ... }, total, truncated }. Transport only -- the candidate box that asked for it matches the
-- reply against its own context and requestId (ECPlayerPicker:owns), so the market page, the
-- auction page and the two admin pages never read each other's answer. The listener is the
-- market one, the way every auction reply already rides it.
handlers["market.sellers"] = function(args)
    notify(C.marketListeners, "market", "sellers", args)
end

-- market.priceRef reply: { requestId, item, state = "none"|"running"|"ready"|"failed",
-- generatedAt, days, byCurrency = { [cur] = { n, units, median, lo, hi } } }. Transport only --
-- the listing dialog that asked matches it on its own requestId (ECPanelDialogs).
handlers["market.priceRef"] = function(args)
    notify(C.marketListeners, "market", "priceRef", args)
end

-- `seller` is an exact account name: the server compares it byte for byte, and it is a condition
-- of its own -- the keyword still searches item and seller text the way it always did. `types`
-- are the item types the keyword names in the player's language (C.ItemPicker.queryTypes).
function C.requestMarket(opts)
    opts = opts or {}
    send("market.browse", { category = opts.category, query = opts.query, types = opts.types, sort = opts.sort,
        page = opts.page, seller = opts.seller, currency = opts.currency or "all" })
end
function C.requestMyListings() askSnapshot(listingsSnapshot) end
-- requestId (optional) comes back on the reply: a dropped item waits for its own read
function C.requestCandidates(requestId) send("market.candidates", { requestId = requestId }) end
-- `itemIds` is the whole lot the player picked; `price` is the total for it.
function C.listItem(itemIds, price, currency, requestId)
    send("market.list", { itemIds = itemIds, price = price, currency = currency, requestId = requestId })
end
function C.buyListing(listingId, price, currency, requestId, acceptMail)
    send("market.buy", { listingId = listingId, price = price, currency = currency, requestId = requestId, acceptMail = acceptMail })
end
function C.cancelListing(listingId, requestId) send("market.cancel", { listingId = listingId, requestId = requestId }) end
function C.requestMarketHistory(requestId)
    requestId = requestId or C.newRequestId()
    send("market.history", { requestId = requestId })
    return requestId
end

-- ---------- auction (stage F) ----------
-- The auction pages ride the market listener (C.onMarket): the kinds are prefixed "auction.",
-- so one subscription keeps every server-driven refresh (and market.notice) in one place.

-- Browse page: { page, pages, total, items = { {id, seller, item, name, category, qty,
-- startPrice, bid?, bidder?, bids, at, expiresAt, minNext, mine, leading, state? (Codec.preview)},
-- ... }, sort, query, currency, minHours, maxHours, incrementPercent,
-- feePercent, taxPercent, maxAuctions, mine, atTerminal }.
C.auction = nil
-- Own auctions: { selling = { view... }, bidding = { view... }, atTerminal, maxAuctions }.
C.myAuctions = nil
-- Auction history (auction.history reply): the server filters the daily event files it already
-- writes -- no ledger of its own -- and answers { history = true, entries = { {kind, auctionId,
-- listingId, ts, epoch, seq, txId?, item?, qty?, seller?, bidder?, buyer?, previous?, price?,
-- currency?, rolledBack}, ... } (oldest first, at most 200), total, truncated, query, auctionId?,
-- requestId?, error? }. `price` is what the auction quoted (the opening bid, one bid, the winning
-- amount) -- never a wallet delta, so two bids in a row are two amounts and not a double charge.
C.auctionHistory = nil

-- create/cancel answer with the fresh { selling, bidding, biddingTotal } set; the page-level
-- fields (atTerminal, maxAuctions) only come with auction.mine, so they are kept. `bidding` is cut
-- at the server's cap (soonest-ending first); biddingTotal counts every auction bid on.
local function setMyAuctions(mine)
    if type(mine) ~= "table" then return end
    C.myAuctions = C.myAuctions or {}
    C.myAuctions.selling = mine.selling or {}
    C.myAuctions.bidding = mine.bidding or {}
    C.myAuctions.biddingTotal = tonumber(mine.biddingTotal)
end

handlers["auction.browse"] = function(args)
    notify(C.marketListeners, "market", "auction.browse", args)
end

handlers["auction.mine"] = function(args)
    if args.requestId ~= nil and auctionsSnapshot:accept(args) == "stale" then return end
    C.myAuctions = args
    notify(C.marketListeners, "market", "auction.mine", args)
end

-- auction.create reply: { ok, error?, requestId, auctionId?, qty?, fee?, expiresAt?, mine }
handlers["auction.create"] = function(args)
    setUnclaimed(args)
    setMyAuctions(args.mine)
    if args.ok then C.requestWallet() end
    notify(C.marketListeners, "market", "auction.create", args)
end

-- auction.bid reply: { ok, error?, requestId, auctionId, amount, minNext, reserved, balance }.
-- A bid moves money into `reserved`, so the wallet card is refreshed the way a purchase is.
handlers["auction.bid"] = function(args)
    setUnclaimed(args)
    if args.ok then C.requestWallet() end
    notify(C.marketListeners, "market", "auction.bid", args)
end

-- auction.cancel reply: { ok, error?, requestId, auctionId, mailId, delivered, deliveryError?,
-- deliveredQty, remainingQty, childMailId?, mine, unclaimed }
handlers["auction.cancel"] = function(args)
    setUnclaimed(args)
    setMyAuctions(args.mine)
    notify(C.marketListeners, "market", "auction.cancel", args)
end

-- auction.history reply. Transport only: a search is typed, so two answers can be in flight at
-- once and only the page's own read gate knows which question is still in force. It writes
-- C.auctionHistory after it accepted the answer; a refusal never becomes a snapshot.
handlers["auction.history"] = function(args)
    notify(C.marketListeners, "market", "auction.history", args)
end

function C.requestAuctions(opts)
    opts = opts or {}
    send("auction.browse", { page = opts.page, sort = opts.sort, query = opts.query, types = opts.types,
        seller = opts.seller, currency = opts.currency or "all" })
end

-- The public seller candidates both browse pages (and the two admin pages) type into. The caller
-- owns the requestId and the throttle: this is the wire and nothing else.
function C.requestSellers(query, context, requestId)
    send("market.sellers", { query = query, context = context, requestId = requestId })
end
-- The caller owns the requestId and the throttle (the listing dialog: one in flight, > 500 ms).
function C.requestPriceRef(item, requestId)
    send("market.priceRef", { item = item, requestId = requestId })
end
function C.requestMyAuctions() askSnapshot(auctionsSnapshot) end
-- `itemIds` is the whole lot the player picked; `startPrice` is the opening bid for it; `minutes`
-- is how long it runs (inside the host's AuctionMinHours..AuctionMaxHours, counted in minutes).
function C.createAuction(itemIds, startPrice, minutes, currency, requestId)
    send("auction.create", { itemIds = itemIds, startPrice = startPrice, minutes = minutes, currency = currency, requestId = requestId })
end
function C.bidAuction(auctionId, amount, currency, requestId)
    send("auction.bid", { auctionId = auctionId, amount = amount, currency = currency, requestId = requestId })
end
function C.cancelAuction(auctionId, requestId) send("auction.cancel", { auctionId = auctionId, requestId = requestId }) end
-- `query` searches the whole visible history (auction id, account, item; `types` as in
-- C.requestMarket), `auctionId` pins one auction and asks for its public timeline instead.
-- Returns the requestId the reply will echo.
function C.requestAuctionHistory(opts)
    opts = opts or {}
    local requestId = opts.requestId or C.newRequestId()
    send("auction.history", { query = opts.query, types = opts.types, auctionId = opts.auctionId, requestId = requestId })
    return requestId
end

-- ---------- buy orders (wanted) ----------
-- The buy-order page (ECPanelWanted) rides the market listener like the auction pages do: every
-- reply arrives as "wanted.<command>". Transport only -- the page matches each answer against the
-- requestId it sent (its own read gates and its one write in flight) before any of it becomes a
-- snapshot, so a refusal or a late answer never replaces what is on screen. A write that moved
-- money (create / fill / raise / cancel) has the wallet card read again, the way a purchase does.
local WANTED_MONEY = { create = true, fill = true, raise = true, cancel = true }
for _, command in ipairs({ "browse", "mine", "candidates", "create", "fill", "cancel", "offer", "raise",
    "dismiss", "history" }) do
    local kind = "wanted." .. command
    handlers[kind] = function(args)
        setUnclaimed(args)
        if args.ok and WANTED_MONEY[command] then C.requestWallet() end
        notify(C.marketListeners, "market", kind, args)
    end
end

-- `command` is one of the wanted.* commands above; the caller owns the requestId and the pacing.
function C.sendWanted(command, args)
    send("wanted." .. command, args)
end

-- Picked-up furniture has no item script of its own: it is made from "Moveables.<sprite>" and
-- then calls itself "<module>.<sprite>" after the shared Base.Moveable script
-- (InventoryItemFactory.java:87-92, 144-150), so getItemName answers the raw type
-- (LuaManager.java:8749-8763). The inventory names it from the sprite instead (Moveable.java:151-174):
-- GroupName + CustomName through the moveables dictionary, "(n/m)" on a piece of a multi-tile
-- object. The sprite, or nil for a type with a script or a name no tile answers with a
-- CustomName. getSprite makes and keeps a placeholder for a name it does not know
-- (IsoSpriteManager.java:47-49, 77-81), so the named map is asked first: an item whose MOD was
-- removed must not leave a fake sprite behind.
function C.moveableSprite(fullType)
    local sprite = type(fullType) == "string" and string.match(fullType, "^[^.]+%.(.+)$") or nil
    if sprite == nil or sprite == "Moveable" then return nil end
    local ok, own = pcall(function()
        if ScriptManager.instance:FindItem(fullType) ~= nil then return false end
        if not getSpriteManager(sprite):getNamedMap():containsKey(sprite) then return false end
        local props = getSprite(sprite):getProperties()
        return props ~= nil and props:has("CustomName")
    end)
    return (ok and own) and sprite or nil
end

local function moveableLabel(sprite)
    local ok, spr, name = pcall(function()
        local s = getSprite(sprite)
        local props = s and s:getProperties()
        if not (props and props:has("CustomName")) then return s, nil end
        local n = props:get("CustomName")
        if props:has("GroupName") then n = props:get("GroupName") .. " " .. n end
        return s, Translator.getMoveableDisplayName(n)
    end)
    if not ok or type(name) ~= "string" or name == "" then return nil end
    pcall(function()
        local grid = spr:getSpriteGrid()
        if grid == nil then return end
        local part = spr:getProperties():has("ForceSingleItem") and "1/1"
            or (tostring(grid:getSpriteIndex(spr) + 1) .. "/" .. tostring(grid:getSpriteCount()))
        name = getText("IGUI_MinidoracatEconomy_Paren", name, part)
    end)
    return name
end

-- Localised item name (engine call, cached): the notice toast needs it before any UI exists.
-- getItemName is the name the inventory shows: a car part's three vehicle classes share one
-- translated name, and it adds the class ("Gas Tank - Big (Sports Vehicle)";
-- IGUI_ItemNameMechanicalType, LuaManager.java:8749-8763, InventoryItem.getName), which
-- getItemNameFromFullType leaves out.
local itemLabels = {}
function C.itemLabel(fullType)
    local name = itemLabels[fullType]
    if name == nil then
        local sprite = C.moveableSprite(fullType)
        name = sprite and moveableLabel(sprite)
        if name == nil then
            -- the engine names a type whose mod is gone after the Base item of the same short name
            local ok, value = pcall(function() return EC.itemScript(fullType) and getItemName(fullType) end)
            name = (ok and type(value) == "string" and value ~= "") and value or tostring(fullType)
        end
        itemLabels[fullType] = name
    end
    return name
end

-- A buy order's name: its main item, and on an order of several types (kinds = 1 + its alts)
-- "<main> and N types" (Wanted_ItemGroup). One type reads exactly like C.itemLabel.
function C.wantedName(fullType, kinds)
    local name = type(fullType) == "string" and C.itemLabel(fullType) or tostring(fullType or "-")
    local n = math.floor(tonumber(kinds) or 1)
    if n > 1 then return getText("IGUI_MinidoracatEconomy_Wanted_ItemGroup", name, tostring(n)) end
    return name
end

-- One id per request; the server echoes it so a reply can be matched to its dialog.
local requestCounter = 0
function C.newRequestId()
    requestCounter = requestCounter + 1
    return tostring(EC.now()) .. "-" .. requestCounter
end

-- Toast through the UI framework when present (family rule: capability probe, never a hard call).
-- Notifications: three lines at most (rev 5 maxLines; an older framework ignores it and
-- truncates), held for the player's ToastSeconds option.
-- While the Economy Center is on screen the stack moves below the window's top band (rev 12
-- toastAvoid): title bar, the location row with the balances, and the page's first row of actions
-- (market / auction / buy orders: the card title and the toolbar under it, down to its bottom
-- edge - the tabs and the gold list / create button live there). The whole window cannot be avoided - at its
-- default size nothing fits below or beside it - and a toast over the right end of a table for a
-- few seconds is better than one over the balances or the claim-all button. Registered once; the
-- window is only looked up, never created, and nothing is allocated per frame.
local toastAvoidSet = false
local function economyWindowRect()
    local w = C.Panel and C.Panel.window
    if w == nil or not w:getIsVisible() then return nil end
    local g, titleH = w.g, (C.UI and C.UI.CARD_TITLE_H) or 36
    local band = w.height
    if g ~= nil and g.contentY ~= nil then
        band = g.contentY + titleH
        if w.tab == "Market" and g.marketNoteY then band = g.marketNoteY
        elseif w.tab == "Auction" and g.auctionNoteY then band = g.auctionNoteY
        elseif w.tab == "Wanted" and w.wanted and w.wanted.g and w.wanted.g.noteY then band = w.wanted.g.noteY end
    end
    return w:getAbsoluteX(), w:getAbsoluteY(), w.width, math.min(w.height, band)
end
function C.toast(message)
    local ui = MinidoracatUI and MinidoracatUI.v1
    if ui and ui.API_MAJOR == 1 and ui.CAPABILITIES and ui.CAPABILITIES.toast == true then
        if not toastAvoidSet and (ui.API_REVISION or 0) >= 12 and ui.CAPABILITIES.toastAvoid == true then
            toastAvoidSet = pcall(ui.Toast.setAvoid, "MinidoracatEconomyFor42", economyWindowRect)
        end
        local hold = EC.Options and EC.Options.toastHoldMs() or 5000
        pcall(ui.Toast.show, { title = getText("IGUI_MinidoracatEconomy_Toast_Title"), message = message, holdMs = hold, maxLines = 3 })
    end
end

-- A suspended login discards account data until the next handshake.
C.identityUnverified = false
C.identityListeners = {}
function C.onIdentity(fn) C.identityListeners[#C.identityListeners + 1] = fn end
local function setIdentity(unverified)
    if C.identityUnverified == unverified then return end
    C.identityUnverified = unverified
    notify(C.identityListeners, "identity", unverified and "unverified" or "verified", {})
end

local function clearAccount()
    if C.session then C.ReadGate.changeAccount(requestCounter) end
    for _, gate in ipairs(snapshotGates) do
        -- The server paces reads by login, not wallet. Keep only the cooldown.
        if gate.pending then gate.doneAt = EC.now() end
        gate.query, gate.wanted, gate.pending = nil, nil, nil
        gate.sentId, gate.sentQuery = nil, nil
        gate.settled, gate.timedOut = nil, nil
    end
    if snapshotPumping then
        snapshotPumping = false
        Events.OnTick.Remove(snapshotPump)
    end
    C.session = nil
    C.exchangeSources = nil
    C.unclaimed = 0
    C.wallet = nil
    C.rewards = nil
    C.rewardsError, C.seasonState = nil, nil
    seasonGeneration, leaderboardSentGeneration = seasonGeneration + 1, nil
    C.leaderboard, C.leaderboardError = nil, nil
    C.shop, C.shopError = nil, nil
    shopStateChanged()
    dropRestocks()
    C.mail, C.recoveryHeld = nil, 0
    C.market = nil
    C.myListings, C.myListingsError = nil, nil
    C.candidates = nil
    C.marketHistory = nil
    C.auction, C.myAuctions, C.auctionHistory = nil, nil, nil
    -- listing requests: the summary was the old account's; its answers still on the way are
    -- dropped, and the login's command window still runs from the one in flight
    C.listingInfo = nil
    listingRetired = requestCounter
    if listingSlot.id ~= nil then listingSlot.id, listingSlot.doneAt = nil, EC.now() end
    checkinRequestId = nil
end

-- While nothing answers: the login is refused, or (args.off) the server runs no economy at all.
function C.unansweredTitle()
    return getText(C.offReason and "IGUI_MinidoracatEconomy_Off" or "IGUI_MinidoracatEconomy_Player_IdentityUnverified")
end

function C.offText()
    return getTextOrNull("IGUI_MinidoracatEconomy_Off_" .. tostring(C.offReason)) or getText("IGUI_MinidoracatEconomy_Off_unknown")
end

handlers["identity.unverified"] = function(args)
    if args.off then
        -- It stays off until the server restarts, so for the rest of this session. A login that was
        -- already refused tells its listeners again: the page has another reason to give.
        C.offReason, C.identityUnverified = args.off, nil
        clearAccount()
        setIdentity(true)
        C.toast(C.unansweredTitle())
        return
    end
    -- The server pushes reward states to verified seats only, so a notice numbered below the state
    -- shown is older than a verification that followed it: nothing in it holds any more.
    local seq = tonumber(args.seq)
    if seq and seq < rewardsSeq then return end
    -- The server answers this player as nobody now and its pushes skip it: an open claim (the
    -- toolbar dot) and a mail count are not this player's any more, until identity.verified says
    -- hello and gets fresh ones. Cleared first, so the listeners below already see it gone. A mail
    -- count still on its way is refused while unverified (setUnclaimed); the notice's number
    -- (ECIdentity) is the floor for reward snapshots: one that left before it cannot bring the
    -- claim back, one sent after a later verification is kept even when it lands ahead of hello.ack.
    clearAccount()
    rewardsSeq = math.max(rewardsSeq, seq or 0)
    setIdentity(true)
    C.toast(getText("IGUI_MinidoracatEconomy_Identity_Unverified"))
end

-- A recovery notice to online administrators.
handlers["recovery.resurrection"] = function(args)
    local panel = C.AdminPanel
    if not (panel and panel.canRead and panel.canRead()) then return end
    C.toast(getText("IGUI_MinidoracatEconomy_Admin_Resurrection", tostring(args.name), tostring(args.items)))
end

-- The session this client never received while it was refused: say hello again.
handlers["identity.verified"] = function() send("hello") end

local function onServerCommand(module, command, args)
    if module ~= EC.COMMAND_MODULE or C.offReason then return end
    -- Rewards have their own sequence fence. Only hello can reopen the account.
    if C.identityUnverified and command ~= "hello.ack" and command ~= "rewards.state"
        and command ~= "identity.unverified" and command ~= "identity.verified" then return end
    local handler = handlers[command]
    if not handler then return end
    -- A replacement player can get a new wallet without a preceding refusal.
    if command == "hello.ack" and type(args) ~= "table" then return end
    if command == "hello.ack" and C.session and C.session.account ~= args.account then
        clearAccount()
        setIdentity(true)
    end
    local ok, err = pcall(handler, args or {})
    if not ok then
        EC.log("server command " .. tostring(command) .. " failed: " .. tostring(err))
    elseif command == "hello.ack" then
        setIdentity(false)
    end
end

local sent = false
local function firstTick()
    Events.OnTick.Remove(firstTick)
    if sent then return end
    sent = true
    send("hello")
end

local function onGameStart()
    sent, checkinRequestId, rewardsSeq = false, nil, 0
    C.identityUnverified, C.offReason = false, nil
    C.optionsRev, C.currenciesRev = nil, nil      -- another server counts its own
    clearAccount()      -- a single-player game after a server as well: nothing of that server stays
    if not isClient() then return end
    C.terminals = {}
    C.mapAtms = {}
    Events.OnTick.Add(firstTick)
end

Events.OnGameStart.Add(onGameStart)
Events.OnServerCommand.Add(onServerCommand)
-- Re-evaluate a replacement player and refresh both the login and wallet.
Events.OnCreatePlayer.Add(function(playerNum)
    if playerNum ~= 0 or not isClient() or not sent then return end
    send("hello")
end)

-- Client half of the integration facade (spec 21.1). Other mods that want to move money go
-- through their own server handler and MinidoracatEconomy.v1 on the server; the client exposes
-- the wallet snapshot this UI already holds and, from rev 2, the entitlement transport
-- (ECEntitlementClient: state / quote / purchase / auto-renew consent / order lookup, all priced
-- and decided by the server). CAPABILITIES.rentals: quote and auto-renew name a rental id (each
-- rental order is its own lease). CAPABILITIES.freeze (rev 3): a rental can read `frozen` (its
-- product's mod is missing on the server; times shown as if it came back now).
-- CAPABILITIES.shopAdd (rev 4): openAdminShop. CAPABILITIES.uniqueItemViews (rev 5): a mod that
-- registered a unique item type on the server words its listings here - registerItemView(fullType,
-- fn(view, row) -> { already translated lines }) for every listing detail (the server's row.view),
-- registerRefusalText(fullType, fn(detail) -> text) for its unique_refused (ECPanelWidgets reads
-- both, each call in pcall). CAPABILITIES.rentalPeriods (rev 6): Entitlements.quote takes a
-- trailing `periods` (1..RENTAL_PERIODS_MAX), one order paying that many rental periods.
-- CAPABILITIES.adminSources (rev 7): openAdminSources.
-- CAPABILITIES.shopState (rev 8): getShopItem / onShopChanged, what the shop asks for one item now.
-- API_MAJOR lives on the server table on purpose: probing
-- `MinidoracatEconomy.v1.API_MAJOR` on the client stays nil.
require "MinidoracatEconomy/ECEntitlementClient"
C.itemViews, C.refusalTexts = C.itemViews or {}, C.refusalTexts or {}
local function registerHook(set)
    return function(fullType, fn)
        if type(fullType) ~= "string" or fullType == "" or type(fn) ~= "function" then return false, "invalid_args" end
        set[fullType] = fn
        return true
    end
end
EC.v1 = EC.v1 or {}
EC.v1.Client = {
    API_MAJOR = 1,
    API_REVISION = 8,
    CAPABILITIES = { wallet = true, entitlements = true, adminPlans = true, rentals = true, freeze = true,
        shopAdd = true, uniqueItemViews = true, rentalPeriods = true, adminSources = true, shopState = true },
    RENTAL_PERIODS_MAX = C.Entitlements.RENTAL_PERIODS_MAX,
    registerItemView = registerHook(C.itemViews),
    registerRefusalText = registerHook(C.refusalTexts),
    getWallet = function() return C.wallet end,
    onWalletChanged = C.onWallet,
    getShopItem = shopItem,
    onShopChanged = function(fn)
        if type(fn) ~= "function" then return false, "invalid_args" end
        table.insert(C.shopStateListeners, fn)
        return true
    end,
    Entitlements = C.Entitlements,
    -- Opens the Economy admin window on the integration plan page (a read-only overview; the
    -- terms are the source mod's own). false when this player may not read the admin pages.
    openAdminPlans = function(sourceMod, productId)
        local AW = C.AdminWindow
        if AW == nil or AW.openPlans == nil then return false end
        return AW.openPlans(sourceMod, productId) == true
    end,
    -- Opens the admin window's integration sources page with that mod's source picked, where the
    -- economy write role sets its daily caps. true, or false and invalid_args / forbidden / unavailable.
    openAdminSources = function(sourceMod)
        local AW = C.AdminWindow
        if AW == nil or AW.openSources == nil then return false, "unavailable" end
        return AW.openSources(sourceMod)
    end,
    -- Opens the admin window's shop page with every listed full type the catalog does not sell
    -- yet as a new SKU draft (at most 64; repeats and unknown types skipped). The admin prices
    -- and applies each one. true, or false and invalid_args / forbidden / unavailable.
    openAdminShop = function(sourceMod, items)
        local AW = C.AdminWindow
        if AW == nil or AW.openShop == nil then return false, "unavailable" end
        return AW.openShop(sourceMod, items)
    end,
}

return C
