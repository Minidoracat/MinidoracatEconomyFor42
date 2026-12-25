-- MinidoracatEconomyFor42 - client-side preferences (PZAPI.ModOptions, per player, saved by the
-- engine into ModOptions.ini; the main-menu "Mod Options" page shows them too).
--
--   ToastSeconds   how long a notification stays (2-10 s, default 5)
--   RestockNotice  does a restocked limited shop item show a notification (default on); the
--                  window's preference popover writes the same option
--   PanelOpacity   opacity of the economy window's chrome (30-100 %, default 100); the slider in
--                  the window's title row writes the same option (and saves it at once)
--   NavCollapsed*  one per window (player / admin): is the navigation strip a narrow icon rail
--                  instead of icons with words (default off, i.e. expanded). The strip's own
--                  toggle writes the same option, so the two ways of saying it never disagree.
--   ShowButton     does the Economy Center entry show (the family toolbar slot, or the fallback
--                  floating button without one); default on. Off leaves the hotkey as the way in.
--   *Grid          one per item page (shop / market browse / auction browse): does the page show
--                  its items as a grid of tiles instead of the table (default off, i.e. the
--                  table). The page's own List / Grid switch writes the same option.
--
-- Engine: PZAPI/ModOptions.lua (client) - create/addSlider/addTickBox/getOption/getValue/
-- setValue/save; the MiniMap does the same for its own knobs. A tick box answers a boolean, so
-- every read here is an explicit nil/type test: `opt and opt:getValue() or default` would turn a
-- stored `false` back into the default and the collapsed state would never survive a session.

if not MinidoracatEconomy then require "MinidoracatEconomy/ECCore" end
local EC = MinidoracatEconomy
EC.Options = EC.Options or {}
local O = EC.Options

O.TOAST_MIN, O.TOAST_MAX, O.TOAST_DEFAULT = 2, 10, 5
O.OPACITY_MIN, O.OPACITY_MAX, O.OPACITY_DEFAULT = 30, 100, 100

local options = nil

local function option(id)
    if options then return options:getOption(id) end
    return nil
end

local function number(id, fallback, lo, hi)
    local opt = option(id)
    local v = opt and tonumber(opt:getValue()) or nil
    if v == nil then return fallback end
    if v < lo then v = lo elseif v > hi then v = hi end
    return v
end

-- Seconds a toast holds on screen (the panel's preference popover edits it).
function O.toastSeconds()
    if not options then return O.fallbackToast or O.TOAST_DEFAULT end
    return number("ToastSeconds", O.TOAST_DEFAULT, O.TOAST_MIN, O.TOAST_MAX)
end

function O.toastHoldMs()
    return O.toastSeconds() * 1000
end

-- Panel chrome opacity, 0.3..1.
function O.panelOpacity()
    return number("PanelOpacity", O.OPACITY_DEFAULT, O.OPACITY_MIN, O.OPACITY_MAX) / 100
end

local function apply()
    local C = EC.Client
    if C and C.UI and C.UI.setAlpha then C.UI.setAlpha(O.panelOpacity()) end
end

-- The title-row slider: percent 30..100, applied at once; saved through the engine unless
-- deferSave (a drag in progress: ModOptions:save writes the ini, once per mouse-up is enough).
local dirty = false
function O.setPanelOpacity(percent, deferSave)
    local v = math.floor((tonumber(percent) or O.OPACITY_DEFAULT) + 0.5)
    if v < O.OPACITY_MIN then v = O.OPACITY_MIN elseif v > O.OPACITY_MAX then v = O.OPACITY_MAX end
    local opt = option("PanelOpacity")
    if opt then
        pcall(function() opt:setValue(v) end)
        dirty = true
        if not deferSave then O.flush() end
    else
        O.fallbackOpacity = v
    end
    apply()
end

function O.setToastSeconds(seconds, deferSave)
    local v = math.floor((tonumber(seconds) or O.TOAST_DEFAULT) + 0.5)
    if v < O.TOAST_MIN then v = O.TOAST_MIN elseif v > O.TOAST_MAX then v = O.TOAST_MAX end
    local opt = option("ToastSeconds")
    if opt then
        pcall(function() opt:setValue(v) end)
        dirty = true
        if not deferSave then O.flush() end
    else
        O.fallbackToast = v
    end
end

-- Never `and`/`or` over the value itself: false is an answer here.
local restockFallback = true
function O.restockNotice()
    local opt = option("RestockNotice")
    if opt == nil then return restockFallback end
    return opt:getValue() ~= false
end

function O.setRestockNotice(on)
    local opt = option("RestockNotice")
    if opt == nil then
        restockFallback = on
        return
    end
    opt:setValue(on)
    dirty = true
    O.flush()
end

function O.flush()
    if not dirty then return true end
    local ok, err = pcall(PZAPI.ModOptions.save, PZAPI.ModOptions)
    if not ok then
        EC.log("ModOptions.ini save failed: " .. tostring(err))
        local C = EC.Client
        if C and C.toast then C.toast(getText("UI_MinidoracatEconomy_PreferencesSaveFailed")) end
        return false
    end
    dirty = false
    return true
end

-- ---------- navigation strip ----------
--
O.NAV_OPTION = { player = "NavCollapsedPlayer", admin = "NavCollapsedAdmin" }
local navFallback = {}

local function navOption(preference)
    local id = O.NAV_OPTION[preference]
    if id then return option(id) end
    return nil
end

-- true = narrow icon rail. Never `and`/`or` over the value itself: false is an answer here.
function O.navigationCollapsed(preference)
    local opt = navOption(preference)
    if opt == nil then return navFallback[preference] == true end
    return opt:getValue() == true
end

-- Written by the strip's own toggle. One click, one ini write (a drag is the slider's problem,
-- not this one's), and no server round trip: this is a client preference and nothing else.
function O.setNavigationCollapsed(preference, collapsed)
    if O.NAV_OPTION[preference] == nil then return end
    local v = collapsed == true
    local opt = navOption(preference)
    if opt == nil then
        navFallback[preference] = v
        return true
    end
    opt:setValue(v)
    dirty = true
    return O.flush()
end

-- ---------- list or grid on the item pages ----------
--
O.VIEW_OPTION = { shop = "ShopGrid", market = "MarketGrid", auction = "AuctionGrid" }
local viewFallback = {}

-- true = the page's grid of tiles. Never `and`/`or` over the value itself: false is an answer here.
function O.gridView(page)
    local id = O.VIEW_OPTION[page]
    local opt = id and option(id) or nil
    if opt == nil then return viewFallback[page] == true end
    return opt:getValue() == true
end

-- Written by the page's own List / Grid switch: one click, one ini write, no server round trip.
function O.setGridView(page, grid)
    local id = O.VIEW_OPTION[page]
    if id == nil then return end
    local v = grid == true
    local opt = option(id)
    if opt == nil then
        viewFallback[page] = v
        return true
    end
    opt:setValue(v)
    dirty = true
    return O.flush()
end

-- ---------- entry button ----------
--
-- Cached because the toolbar asks every frame. Read at game start (the engine has loaded
-- ModOptions.ini by then) and on "Accept"; no ModOptions or no stored value = shown.
O.showButton = true

local function readShowButton()
    local opt = option("ShowButton")
    O.showButton = opt == nil or opt:getValue() ~= false
end

local function accept()
    apply()
    readShowButton()
    local F = EC.Client and EC.Client.FloatButton
    if F then F.sync() end
    -- a list / grid choice made on the options screen shows on the open window at once
    local win = EC.Client and EC.Client.Panel and EC.Client.Panel.window
    if win ~= nil and win.layout ~= nil then win:layout() end
end

if PZAPI and PZAPI.ModOptions then
    options = PZAPI.ModOptions:create("MinidoracatEconomy", "UI_MinidoracatEconomy_Options")
    options:addSlider("ToastSeconds", "UI_MinidoracatEconomy_ToastSeconds", O.TOAST_MIN, O.TOAST_MAX, 1, O.TOAST_DEFAULT,
        "UI_MinidoracatEconomy_ToastSeconds_tooltip")
    options:addTickBox("RestockNotice", "UI_MinidoracatEconomy_RestockNotice", true,
        "UI_MinidoracatEconomy_RestockNotice_tooltip")
    options:addSlider("PanelOpacity", "UI_MinidoracatEconomy_PanelOpacity", O.OPACITY_MIN, O.OPACITY_MAX, 5, O.OPACITY_DEFAULT,
        "UI_MinidoracatEconomy_PanelOpacity_tooltip")
    -- Off = icons with words, on = the narrow icon rail. Named per window, because that is the
    -- unit the player thinks in ("the admin window is folded", not "navigation is folded").
    options:addTickBox("NavCollapsedPlayer", "UI_MinidoracatEconomy_NavCollapsedPlayer", false,
        "UI_MinidoracatEconomy_NavCollapsedPlayer_tooltip")
    options:addTickBox("NavCollapsedAdmin", "UI_MinidoracatEconomy_NavCollapsedAdmin", false,
        "UI_MinidoracatEconomy_NavCollapsedAdmin_tooltip")
    -- Off = the page's table, on = its grid of tiles; one per page, like the navigation pair.
    options:addTickBox("ShopGrid", "UI_MinidoracatEconomy_ShopGrid", false,
        "UI_MinidoracatEconomy_ShopGrid_tooltip")
    options:addTickBox("MarketGrid", "UI_MinidoracatEconomy_MarketGrid", false,
        "UI_MinidoracatEconomy_MarketGrid_tooltip")
    options:addTickBox("AuctionGrid", "UI_MinidoracatEconomy_AuctionGrid", false,
        "UI_MinidoracatEconomy_AuctionGrid_tooltip")
    options:addTickBox("ShowButton", "UI_MinidoracatEconomy_ShowButton", true,
        "UI_MinidoracatEconomy_ShowButton_tooltip")
    options.apply = accept   -- the options screen calls this after "Accept"
    -- 原版主選單在沒有任何 MOD 建選項時按「套用」會把 ModOptions.ini 清成 0 byte；框架 rev 23
    -- 從它的備份逐筆補回本 MOD 的設定。OnGameBoot：全部 Lua（含框架）已載入、選項都加完，且早於
    -- OnMainMenuEnter 裡 MainOptions:create 的 load，補回的值會被那次 load 套上。
    Events.OnGameBoot.Add(function()
        local UI = MinidoracatUI and MinidoracatUI.v1
        if UI and UI.API_MAJOR == 1 and type(UI.API_REVISION) == "number" and UI.API_REVISION >= 23
                and UI.CAPABILITIES and UI.CAPABILITIES.modOptionsBackup and UI.ModOptionsBackup then
            local restored = UI.ModOptionsBackup.protect(options)
            if type(restored) == "number" and restored > 0 then
                EC.log("restored " .. restored .. " settings from the backup (ModOptions.ini was wiped)")
            end
        end
    end)
end

-- No ModOptions (stub / very old build): the slider still works for the session.
if not options then
    O.panelOpacity = function() return (O.fallbackOpacity or O.OPACITY_DEFAULT) / 100 end
end

Events.OnGameStart.Add(apply)
-- Before ECFloatButton's own game-start handler (it requires this file first), so it reads the
-- stored choice, not the default.
Events.OnGameStart.Add(readShowButton)
return O
