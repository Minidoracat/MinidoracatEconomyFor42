-- MinidoracatEconomyFor42 — entry button (client). With the framework's family toolbar
-- (MinidoracatUI.v1 CAPABILITIES.dock, rev 13) the entry is one Dock slot and no button of our own
-- exists; otherwise a thin wrapper over MinidoracatUI.v1.FloatButton (no framework -> no button,
-- the hotkey still works). The fallback button's position persists through ISLayoutManager
-- (layout.ini): saved the moment a drag is released, re-applied per resolution on a screen change.
-- Either way the entry shows only on a multiplayer client whose player left ECOptions' ShowButton on.

require "ISUI/ISLayoutManager"
require "MinidoracatEconomy/ECOptions" -- first, so its game-start read of ShowButton runs before ours

if not MinidoracatEconomy or not MinidoracatEconomy.Client or not MinidoracatEconomy.Client.Panel then
    require "MinidoracatEconomy/ECPanel"
end
local EC = MinidoracatEconomy
local C = EC.Client
local O = EC.Options

local F = {}
C.FloatButton = F

local LAYOUT_NAME = "MinidoracatEconomyFloatButton"
local SIZE = 40
local RIGHT_MARGIN = 8
local ICON_SIZE = 28
-- Toolbar / float button only (64 px money pouch, family Dock art 2026-10-21); the currency coin stays
-- EC.CURRENCIES.*.iconDefault (U.drawCoin). Text fallback if it fails to load.
local ICON_PATH = "media/ui/MinidoracatEconomy/dock_pouch.png"
local TEXT = { r = 1, g = 0.85, b = 0.4, a = 1 }
local BADGE = 18                                          -- pending-mail bubble, top right corner
local BADGE_FILL = { r = 0.85, g = 0.2, b = 0.2, a = 1 }  -- the vanilla "unread" red
local BADGE_RIM = { r = 1, g = 1, b = 1, a = 1 }
local DOT = 8                                             -- open check-in, no mail: the toolbar's dot size (Dock DOT)

-- Default slot: right edge, one button below the NoticeBoard one. Shared by the first build and
-- by "this resolution has no record yet", so a new screen lands where a fresh install would.
local function defaultX() return getCore():getScreenWidth() - SIZE - RIGHT_MARGIN end
local function defaultY() return math.floor(getCore():getScreenHeight() / 2 + SIZE) end

local function framework()
    local ui = MinidoracatUI and MinidoracatUI.v1
    if ui and ui.API_MAJOR == 1 and ui.CAPABILITIES and ui.CAPABILITIES.floatButton == true then
        return ui
    end
    return nil
end

-- The bubble is drawn round through the framework's dot texture (Skin.dot) when the toolkit is
-- there. This runs before the panel exists, so C.UI (U.init) may not have run: probe
-- MinidoracatUI.v1.Skin directly, and fall back to the square drawRect bubble without it.
local function skin()
    local ui = MinidoracatUI and MinidoracatUI.v1
    if ui and ui.API_MAJOR == 1 and ui.Skin then return ui.Skin end
    return nil
end

-- What the entry has to say while every window is closed: the mail waiting (C.unclaimed) and a
-- daily check-in that can be claimed now (C.rewards, which ECRewards pushes at login and whenever
-- a claim opens or closes). Called every frame by the toolbar: no tables.
local function unclaimed() return math.floor(tonumber(C.unclaimed) or 0) end
local function claimable()
    local r = C.rewards
    return r ~= nil and r.canClaim == true
end

-- Always one line: the folded toolbar prints it after the entry's name.
local function status()
    local n = unclaimed()
    if n > 0 then
        return getText(claimable() and "IGUI_MinidoracatEconomy_Float_TooltipMailCheckin"
            or "IGUI_MinidoracatEconomy_Float_TooltipMail", tostring(n))
    end
    if claimable() then return getText("IGUI_MinidoracatEconomy_Float_TooltipCheckin") end
    return nil
end

local function drawContent(btn)
    if btn.icon then
        btn:drawTextureScaled(btn.icon, math.floor((btn.width - ICON_SIZE) / 2), math.floor((btn.height - ICON_SIZE) / 2),
            ICON_SIZE, ICON_SIZE, 1, 1, 1, 1)
    else
        local h = getTextManager():getFontHeight(UIFont.Medium)
        btn:drawTextCentre("$", btn.width / 2, (btn.height - h) / 2, TEXT.r, TEXT.g, TEXT.b, TEXT.a, UIFont.Medium)
    end
    -- Pending mailbox items: the bubble is the only hint a player gets while every window is
    -- closed. Drawn, not a texture: it has to carry the number. One digit is a circle, two or
    -- more widen it into a pill so the number keeps its 4 px of air on both sides. Without mail,
    -- a check-in that can be claimed now is a plain dot (the number outranks it, as on the toolbar).
    local n = unclaimed()
    if n <= 0 then
        if claimable() then
            local S = skin()
            if S then
                S.dot(btn, btn.width - DOT - 2, 2, DOT, BADGE_FILL, BADGE_RIM)
            else
                btn:drawRect(btn.width - DOT - 2, 2, DOT, DOT, BADGE_FILL.a, BADGE_FILL.r, BADGE_FILL.g, BADGE_FILL.b)
            end
        end
        return
    end
    local label = n > 99 and "99+" or tostring(n)
    local tm = getTextManager()
    local fh = tm:getFontHeight(UIFont.Small)
    local size = math.max(BADGE, fh + 6)
    local w = math.max(size, tm:MeasureStringX(UIFont.Small, label) + 8)
    local x, y = btn.width - w - 1, 1
    local S = skin()
    if S and w <= size then
        S.dot(btn, x, y, size, BADGE_FILL, BADGE_RIM)
    elseif S then
        S.fill(btn, x, y, w, size, BADGE_FILL, "pill")
        S.border(btn, x, y, w, size, BADGE_RIM, "pill")
    else
        btn:drawRect(x, y, w, size, BADGE_FILL.a, BADGE_FILL.r, BADGE_FILL.g, BADGE_FILL.b)
        btn:drawRectBorder(x, y, w, size, BADGE_RIM.a, BADGE_RIM.r, BADGE_RIM.g, BADGE_RIM.b)
    end
    btn:drawTextCentre(label, x + w / 2, y + math.floor((size - fh) / 2), 1, 1, 1, 1, UIFont.Small)
end

-- Re-read every frame by the framework's tooltip pass: mail and an open check-in outrank the plain label.
function F.tooltip()
    return status() or getText("IGUI_MinidoracatEconomy_Float_Tooltip")
end

-- Dock slot. Callbacks run every frame (framework pcall): no tables, module lookups at call time.
F.dockSpec = {
    id = "economy",
    order = 30,
    label = function() return getText("IGUI_MinidoracatEconomy_Title") end,
    bind = "MinidoracatEconomy_Toggle",
    icon = ICON_PATH,
    onClick = function() C.Panel.toggle() end,
    isActive = function()
        local win = C.Panel and C.Panel.window
        return win ~= nil and win:getIsVisible() == true
    end,
    -- the mail count, else -1 (the toolbar's dot) for a check-in that can be claimed now
    getBadge = function()
        local n = unclaimed()
        if n > 0 then return n end
        return claimable() and -1 or 0
    end,
    getStatus = status,
    -- Same policy as the fallback button (F.sync): multiplayer clients whose player kept it shown.
    isAvailable = function() return isClient() and O.showButton end,
}

-- Registered at load (the framework loads first: require= and Mods= order). A false register or an
-- older framework keeps the FloatButton path below unchanged.
local dock
do
    local ui = MinidoracatUI and MinidoracatUI.v1
    if ui ~= nil and ui.API_MAJOR == 1 and ui.CAPABILITIES ~= nil and ui.CAPABILITIES.dock == true
            and ui.Dock ~= nil and ui.Dock.register(F.dockSpec) == true then
        dock = ui.Dock
    end
    F.docked = dock ~= nil
end

-- Update note (framework rev 24, WhatsNew): the first game after a player's update shows this
-- version's note at the top right. release_train.py ready reads this block by regex: literal
-- strings, one field per line; since moves to a version only when it ships a new note
-- (family conventions.md, in-game update notes).
do
    local ui = MinidoracatUI and MinidoracatUI.v1
    if ui ~= nil and ui.API_MAJOR == 1 and type(ui.API_REVISION) == "number" and ui.API_REVISION >= 24
            and ui.CAPABILITIES ~= nil and ui.CAPABILITIES.whatsNew == true and ui.WhatsNew ~= nil then
        ui.WhatsNew.register({
            modId = "MinidoracatEconomyFor42",
            since = "0.33.0",
            name = "IGUI_MinidoracatEconomy_Title",
            text = "IGUI_MinidoracatEconomy_WhatsNew",
        })
    end
end

-- Reject non-finite saved coordinates; the widget clamps finite out-of-bounds values.
local function coord(value)
    local number = tonumber(value)
    if number and number == number and number ~= math.huge and number ~= -math.huge then
        return number
    end
    return nil
end

-- ISLayoutManager calls funcs.RestoreLayout(target, name, layout) / funcs.SaveLayout(target, ...)
-- on the table passed to RegisterWindow (ISLayoutManager.lua:6-13, 99-113), so these live on F.
-- Coordinates only: visibility is this mod's own policy (MP-client gate, hotkey, panel state), and
-- a layout restore that re-showed the button would undo whatever the player just hid.
function F.RestoreLayout(button, name, layout)
    local x, y = coord(layout.x), coord(layout.y)
    if x and y then button:setPosition(x, y) end
end

function F.SaveLayout(button, name, layout)
    layout.x = button:getX()
    layout.y = button:getY()
    layout.visible = nil -- visibility belongs to the consumer, not the saved layout
end

function F.ensure()
    if F.instance then
        F.instance:setVisible(true)
        return F.instance
    end
    local ui = framework()
    if not ui then return nil end
    local theme = ui.Theme.create()
    local button = ui.FloatButton.new({
        size = SIZE,
        alwaysOnTop = false, -- Keep the launcher below later windows and dialogs.
        x = defaultX(),
        y = defaultY(),
        colors = { surface = theme.colors.surface, hover = theme.colors.hover, border = theme.colors.border },
        drawContent = drawContent,
        onClick = function() C.Panel.toggle() end,
        getTooltip = F.tooltip,
        -- Save the layout only; do not broadcast the OnPostSave event to other listeners.
        onMoved = ISLayoutManager.OnPostSave,
    })
    local ok, tex = pcall(getTexture, ICON_PATH)
    button.icon = (ok and tex) or nil

    F.instance = button
    ISLayoutManager.RegisterWindow(LAYOUT_NAME, F, button) -- TryRestore runs inside
    button:setVisible(true)
    return button
end

-- Core.java:2242-2262 updates dimensions before this event. Restore without showing or writing.
function F.onResolutionChange()
    local button = F.instance
    if not button then return end
    button:setPosition(defaultX(), defaultY()) -- fallback when this resolution has no record
    ISLayoutManager.TryRestore(LAYOUT_NAME)
end

-- Game start, a respawn and the options screen's "Accept" (ECOptions) all land here. Nothing else
-- shows the fallback button, so a button the player switched off stays off.
function F.sync()
    if dock then
        dock.refresh() -- isAvailable decides; recount now instead of at the next poll
        return
    end
    if not isClient() then return end
    if O.showButton then
        F.ensure()
    elseif F.instance then
        F.instance:hideTooltip() -- a hidden button stops its prerender, which is what closes the tip
        F.instance:setVisible(false)
    end
end
Events.OnGameStart.Add(F.sync)
Events.OnCreatePlayer.Add(function(playerNum)
    if playerNum == 0 then F.sync() end
end)
Events.OnResolutionChange.Add(F.onResolutionChange)

return F
