-- MinidoracatEconomyFor42 - terminal right-click menu (client; stage C thin slice, stage A11/A18).
--
-- On a registered terminal square everyone gets "use terminal" (opens the economy center on the
-- shop tab), and on a trade terminal everyone also gets the radio note: what the station is
-- tuned to, whether it picks voices up at all, and every native limit that decides whether a
-- word actually leaves the tile. Terminal managers additionally get "register as ATM" / "register
-- as trade station" on a square that carries an allowed terminal tile (EC.TERMINAL_SPRITES),
-- "unregister" on a registered one and "demolish" on any terminal tile; the server re-validates
-- all of them (ECTerminal.register / unregister / demolish). Changing the kind of a square is
-- unregister then register, exactly as before -- there is no "set kind" call. A terminal manager
-- is EC.canManageTerminals: a role listed in AdminRoles with the native AddItem capability, the
-- server's own rule. OnFillWorldObjectContextMenu: LuaEventManager.java:619-620.
--
-- What this file may and may not claim about the radio: the note is a reading of what the server
-- last told the client (C.radio, the terminal's own radioState) plus the engine's own rules. It
-- is never a promise that somebody heard anything, and the device-panel guard below is a
-- courtesy that keeps a player out of a window that would offer to retune the market's radio --
-- not a lock. The server owns the device and repairs it.

if not MinidoracatEconomy or not MinidoracatEconomy.Client or not MinidoracatEconomy.Client.Panel then
    require "MinidoracatEconomy/ECPanel"
end
-- the shared module that says which IsoRadio is the economy's own (server author's file): the
-- client only ever consumes EC.TradeRadio.isOwned
if not MinidoracatEconomy.TradeRadio then
    require "MinidoracatEconomy/ECTradeRadio"
end
require "MinidoracatEconomy/ECAtmProtection"
local EC = MinidoracatEconomy
local C = EC.Client
local P = C.Panel
local T = "IGUI_MinidoracatEconomy_"

-- The server maps RadioRange=0 to 100000, covering native signed-short radio coordinates.
-- This is the mod's mapping, not a DeviceData maximum.
local RELAY_RANGE_UNLIMITED = 100000

local function spriteName(o)
    local ok, name = pcall(function() return o:getSprite():getName() end)
    return ok and name or nil
end

local function hasTerminalTile(square, worldobjects)
    for _, o in ipairs(worldobjects or {}) do
        local name = spriteName(o)
        if name and EC.TERMINAL_SPRITES[name] then return true end
    end
    local ok, found = pcall(function()
        local objects = square:getObjects()
        for i = 0, objects:size() - 1 do
            local name = spriteName(objects:get(i))
            if name and EC.TERMINAL_SPRITES[name] then return true end
        end
        return false
    end)
    return ok and found == true
end

local function useTerminal()
    local win = P.instance()
    if not win then return end
    win:setVisible(true)
    if win.setTab then win:setTab("Shop") end
end

-- ---------- the radio note ----------

local function tr(key, ...) return getText(T .. key, ...) end

-- 101100 -> "101.1", the same reading the settings page paints for a "mhz" option.
local function mhz(frequency)
    return tostring(frequency / 1000)
end

-- One line per fact the server really sent, then the block of native rules that no setting of
-- this mod can change. A fact that never arrived is left out instead of being guessed at, and
-- nothing here turns a switch that is on into "you were heard".
local function radioLines(terminal)
    local lines = { tr("Terminal_Radio_Locked") }
    local info = C.radio
    if type(info) ~= "table" then
        lines[#lines + 1] = tr("Terminal_Radio_Unknown")
        return lines
    end
    local frequency = tonumber(info.frequency)
    if frequency then lines[#lines + 1] = tr("Terminal_Radio_Freq", mhz(frequency), tr("Radio_Channel")) end
    local relay = info.relayEnabled == true
    lines[#lines + 1] = relay and tr("Terminal_Radio_Relay_On") or tr("Terminal_Radio_Relay_Off")
    local range = tonumber(info.range)
    if relay and range then
        lines[#lines + 1] = range >= RELAY_RANGE_UNLIMITED and tr("Terminal_Radio_Range_Max")
            or tr("Terminal_Radio_Range", tostring(math.floor(range)))
    end
    lines[#lines + 1] = info.summaryEnabled == true and tr("Terminal_Radio_Summary_On") or tr("Terminal_Radio_Summary_Off")
    -- this one station, as of the last terminal list: 'disabled' | 'active' | 'waiting' | 'error'.
    -- An older server that sends no state simply adds no line.
    local state = terminal ~= nil and terminal.radioState or nil
    if type(state) == "string" then
        local text = getTextOrNull(T .. "Terminal_Radio_State_" .. state)
        if text then lines[#lines + 1] = text end
    end
    lines[#lines + 1] = tr("Terminal_Radio_Limits")
    return lines
end

local STATE_TOKENS = { disabled = "textMuted", active = "positive", waiting = "warn", error = "negative" }

-- The same facts as a card: the lock as a chip, one row per fact the server really sent (a fact
-- that never arrived is left out, never guessed), the native rules as the text under them.
local function radioCard(terminal)
    local card = { sourceIcon = "server", iconKey = "server", name = tr("Radio_Channel"),
        chips = { { label = tr("RadioCard_Locked"), token = "warn", dot = true } } }
    local info = C.radio
    if type(info) ~= "table" then
        card.text = tr("Terminal_Radio_Unknown")
        return card
    end
    local rows = {}
    card.rows = rows
    local frequency = tonumber(info.frequency)
    if frequency then rows[#rows + 1] = { label = tr("RadioCard_Freq"), value = tr("RadioCard_FreqValue", mhz(frequency)) } end
    local relay = info.relayEnabled == true
    rows[#rows + 1] = { label = tr("RadioCard_Relay"), value = tr(relay and "RadioCard_On" or "RadioCard_Off"),
        token = relay and "positive" or "textMuted" }
    local range = tonumber(info.range)
    if relay and range then
        rows[#rows + 1] = { label = tr("RadioCard_Range"), value = range >= RELAY_RANGE_UNLIMITED
            and tr("RadioCard_RangeMax") or tr("RadioCard_RangeTiles", tostring(math.floor(range))) }
    end
    local summary = info.summaryEnabled == true
    rows[#rows + 1] = { label = tr("RadioCard_Summary"), value = tr(summary and "RadioCard_SummaryOn" or "RadioCard_Off"),
        token = summary and "text" or "textMuted" }
    local state = terminal ~= nil and terminal.radioState or nil
    local stateText = type(state) == "string" and getTextOrNull(T .. "RadioCard_State_" .. state) or nil
    if stateText then rows[#rows + 1] = { label = tr("RadioCard_State"), value = stateText, token = STATE_TOKENS[state] } end
    rows[#rows + 1] = { label = tr("RadioCard_Limits"), value = tr("RadioCard_LimitsValue") }
    card.text = tr("Terminal_Radio_Limits")
    return card
end

-- Use the card window; a tall native tooltip has no scrolling or keyboard path. The copy text is
-- the full note, line by line.
local function showRadioInfo(terminal)
    local owner = P.instance()
    if not owner or owner:isModal() then return end
    owner:setVisible(true)
    owner.detailList = nil
    local current = C.terminalAt(terminal.x, terminal.y, terminal.z) or terminal
    C.DetailWindow.open(owner, "radio:" .. tostring(terminal.id), tr("Terminal_Radio_Name"),
        table.concat(radioLines(current), "\n"), nil, radioCard(current))
end

-- A native context-menu tooltip (shown while the option is highlighted, mouse or controller).
local function withTip(option, description, name)
    local tip = ISWorldObjectContextMenu.addToolTip()
    tip:setVisible(false)
    if name then tip:setName(name) end
    tip.description = description
    tip.maxLineWidth = 512
    option.toolTip = tip
end

local function addRadioOption(context, terminal)
    local info = C.radio
    withTip(context:addOption(tr("Terminal_Radio"), terminal, showRadioInfo),
        (type(info) == "table"
            and tr(info.relayEnabled == true and "Terminal_Radio_Relay_On" or "Terminal_Radio_Relay_Off")
            or tr("Terminal_Radio_Unknown")) .. "\n" .. tr("Terminal_Radio_Open"),
        tr("Terminal_Radio_Name"))
end

local function onFillMenu(playerNum, context, worldobjects, test)
    if test or not isClient() then return end
    local mapAtmEnabled = EC.mapAtmEnabled()
    local square = nil
    for _, o in ipairs(worldobjects) do
        local ok, sq = pcall(function() return o:getSquare() end)
        if ok and sq then
            square = square or sq
            if mapAtmEnabled and EC.isAtmSquare(sq) then square = sq break end
        end
    end
    if not square then return end
    local x, y, z = square:getX(), square:getY(), square:getZ()
    local terminal = C.terminalAt(x, y, z)
    if terminal or (mapAtmEnabled and EC.isAtmSquare(square)) then
        -- Explicit registrations keep their existing actions and radio information.
        context:addOption(getText(T .. "Terminal_Use"), nil, useTerminal)
        -- everyone reads the radio of a trade station, admin or not: whether it is listening is
        -- exactly what a player standing next to it needs to know before speaking
        if terminal and terminal.kind == "trade" then addRadioOption(context, terminal) end
    end
    -- Both kinds are the same economy terminal; the trade station adds the market radio. Every
    -- manager option says what it does on hover: an admin once picked "ATM" for a station that was
    -- meant to carry the radio, and "remove registration" and "demolish" read alike.
    if not C.offReason and EC.canManageTerminals(getSpecificPlayer(playerNum)) then
        local tile = hasTerminalTile(square, worldobjects)
        if terminal then
            withTip(context:addOption(tr("Terminal_Unregister"), nil, function()
                C.unregisterTerminal(terminal.id, C.newRequestId())
            end), tr("Terminal_Unregister_Tip", tr("Terminal_Kind_" .. tostring(terminal.kind))))
        elseif tile then
            withTip(context:addOption(tr("Terminal_Register"), nil, function()
                C.registerTerminal(x, y, z, "atm", C.newRequestId())
            end), tr("Terminal_Register_Tip"))
            withTip(context:addOption(tr("Terminal_RegisterTrade"), nil, function()
                C.registerTerminal(x, y, z, "trade", C.newRequestId())
            end), tr("Terminal_RegisterTrade_Tip"))
        end
        if tile then
            withTip(context:addOption(tr("Terminal_Demolish"), nil, function()
                C.demolishTerminal(x, y, z, C.newRequestId())
            end), tr("Terminal_Demolish_Tip"))
        end
    end
end

-- Only terminal managers take a terminal down. EC.AtmProtection.blocked is the shared rule the
-- server applies again at completion (the mod's own tiles, registered vanilla consoles, map
-- ATMs); the sledgehammer cursor (ISDestroyCursor.canDestroy, server/BuildingObjects, shared
-- code) asks it first so the refused object never lights up. Vanilla consoles that nobody
-- registered stay destroyable as usual.
local function guardDestroyCursor()
    if not ISDestroyCursor or ISDestroyCursor.MinidoracatEconomyGuarded then return end
    ISDestroyCursor.MinidoracatEconomyGuarded = true
    local base = ISDestroyCursor.canDestroy
    ISDestroyCursor.canDestroy = function(self, object)
        if EC.AtmProtection.blocked(self.character, object) then return false end
        return base(self, object)
    end
end

-- Every way into the vanilla device panel ends in ISRadioWindow.activate: the world context menu
-- (ISRadioAndTvMenu.openTvPanel / .openRadioPanel: ISRadioAndTvMenu.lua:44-50, and
-- ISWorldObjectContextMenu.activateRadio: ISWorldObjectContextMenu.lua:225-227), the double
-- click on the tile (ISObjectClickHandler.lua:243-245) and the controller prompt
-- (ISButtonPrompt:openDeviceOptions: ISButtonPrompt.lua:312-315). Wrapping that one function
-- answers all of them at once: the station's own radio explains itself instead of opening a
-- panel whose dials would retune, mute or switch off the market's frequency. Any other radio --
-- a player's walkie-talkie, a vanilla HAM set, a car radio -- goes through untouched.
--
-- This is client courtesy only. A modified client can still send the device packets the engine
-- accepts from any logged-in player; that is why the server re-asserts the device's settings.
local function guardRadioWindow()
    if not ISRadioWindow or ISRadioWindow.MinidoracatEconomyGuarded then return end
    ISRadioWindow.MinidoracatEconomyGuarded = true
    local base = ISRadioWindow.activate
    ISRadioWindow.activate = function(player, device, ...)
        local ok, owned = pcall(EC.TradeRadio.isOwned, device)
        if not ok then
            EC.log("trade radio identity read failed: " .. tostring(owned))
            C.toast(tr("Terminal_Radio_Unknown"))
            return nil
        end
        if owned then
            C.toast(tr("Terminal_Radio_LockedToast"))
            return nil
        end
        return base(player, device, ...)
    end
end

-- OnAddToMenu (the admin-only terminal entries) is honoured by the recipe list widgets alone
-- (ISRecipeScrollingListBox.lua:344-348, ISTiledIconPanel.lua:193-197). When the build window
-- opens filtered by an item (vanilla "Show build recipes used",
-- ISInventoryPaneContextMenu.doBuildRecipeListForItem), ISEntityUI.OpenBuildWindow selects
-- getRecipeList():getFirstRecipe() without asking it (ISEntityUI.lua:586-595, 42.22.2), so the
-- detail panel could show an entry the list hides. Such a selection moves to the first recipe the
-- list shows; with none, the window closes. Display only: the server refuses the build itself.
local function hiddenFor(player, recipe)
    local fn = recipe and recipe:getOnAddToMenu()
    return fn ~= nil and not callLuaBool(fn, { player = player, recipe = recipe, shouldShowAll = false })
end

local function guardBuildWindow()
    if not ISEntityUI or ISEntityUI.MinidoracatEconomyGuarded then return end
    ISEntityUI.MinidoracatEconomyGuarded = true
    local base = ISEntityUI.OpenBuildWindow
    ISEntityUI.OpenBuildWindow = function(player, ...)
        local result = base(player, ...)
        local ok, err = pcall(function()
            local window = ISEntityUI.GetWindowInstance(player:getPlayerNum(), "BuildWindow")
            local logic = window and window.BuildPanel and window.BuildPanel.logic
            if not logic or not hiddenFor(player, logic:getRecipe()) then return end
            local list = logic:getRecipeList()
            local all = list and list:getAllRecipes()
            for i = 0, (all and all:size() or 0) - 1 do
                local recipe = all:get(i)
                if not hiddenFor(player, recipe) then
                    logic:setRecipe(recipe)
                    return
                end
            end
            window:close()
        end)
        if not ok then EC.log("build window selection guard failed: " .. tostring(err)) end
        return result
    end
end

-- A terminal code as words; a code with no sentence of its own reads as the family's "unknown"
-- sentence, the code in the log.
local function codeText(family, code)
    code = tostring(code)
    local text = getTextOrNull(T .. family .. code)
    if text then return text end
    C.UI.logUnknown(family, code)
    return getText(T .. family .. "unknown")
end

local function onReply(okKey, args)
    if args.ok then
        -- the registration itself succeeded; a warning means a part of it did not (the station's
        -- radio could not be put up yet), and saying so is the whole point of carrying it
        local text = getText(T .. okKey)
        if args.warning ~= nil then text = text .. "\n" .. codeText("Terminal_Warning_", args.warning) end
        C.toast(text)
    else
        C.toast(codeText("Terminal_Error_", args.error))
    end
end

C.handlers["terminal.register"] = function(args) onReply("Terminal_Registered", args) end
C.handlers["terminal.unregister"] = function(args) onReply("Terminal_Unregistered", args) end
C.handlers["terminal.demolish"] = function(args) onReply("Terminal_Demolished", args) end

Events.OnFillWorldObjectContextMenu.Add(onFillMenu)
Events.OnGameStart.Add(guardDestroyCursor)
Events.OnGameStart.Add(guardRadioWindow)
Events.OnGameStart.Add(guardBuildWindow)
