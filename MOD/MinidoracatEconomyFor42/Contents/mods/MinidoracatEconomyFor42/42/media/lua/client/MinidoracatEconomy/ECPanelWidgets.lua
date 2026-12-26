-- Economy Center controls and row presentation shared by its window, dialogs and layout.
-- Owns cached item labels, row formatting, cells and geometry helpers; no window or requests.
require "ISUI/ISComboBox"
require "MinidoracatEconomy/ECBuybackSchedule"
require "MinidoracatEconomy/ECWidgets"
require "MinidoracatEconomy/ECKeyboard"
require "MinidoracatEconomy/ECRowActions"
require "MinidoracatEconomy/ECItemNames"
local EC = MinidoracatEconomy
local C = EC.Client
local U = C.UI
local Keys = C.Keyboard
local R = C.RowActions
local Names = C.ItemNames
local W = {}
C.PanelWidgets = W

local PAD, ROW, CHIP_H, COIN_SMALL, T = U.PAD, U.ROW, U.CHIP_H, U.COIN_SMALL, U.T
local fontH = U.fontH
local color, fill, text, textWidth, fitText = U.color, U.fill, U.text, U.textWidth, U.fitText
local textRight, textCentre, strike, drawCoin = U.textRight, U.textCentre, U.strike, U.drawCoin
local stampText, durationText, amountText = U.stampText, U.durationText, U.amountText
local function rowBackground(cell) return U.framework.Table.rowBackground(cell) end

local ITEM_ICON = 32

-- Two text lines plus the item icon; the font scale decides, not a constant (fontH is filled by
-- U.init, so this is a function and not a load-time number).
local function itemRowHeight()
    return math.max(math.floor(ROW * 1.6), fontH.small * 2 + 16)
end

-- Picker tile (the backpack grid): a 48px icon over one fitted name line, the way the vanilla
-- inventory paints an item, and under it one short line for where an equipped item is (worn, in
-- hand). 72x100 at the default font (16 px), taller when the player scales the UI font.
local TILE_ICON = 48
local function tileSize()
    return 72, TILE_ICON + fontH.small * 2 + 20
end

local function newEntry(width, height, placeholder, numbers)
    return U.newEntry(width, height, { maxLen = 32, clear = true, placeholder = placeholder, numbers = numbers })
end

-- "Label: value", the line shape every reader in this window uses (full-width colon in CH/JP).
local function detailLine(key, value)
    return getText(T .. "Detail_Line", getText(T .. key), tostring(value))
end

-- How tall `lines` becomes inside a reader `width` wide: the same wrap U.setWrappedText applies
-- (one line per wrapped part, at the small font), so a dialog can size its reader to its own
-- text before writing it. Layout only.
local function readerHeight(lines, width)
    local w, n = math.max(80, width - 20), 0
    for i = 1, #lines do
        local s = lines[i]
        if s == "" then n = n + 1 else n = n + #U.wrapText(s, w, math.huge) end
    end
    return n * fontH.small + 12
end

local function setSummary(dlg, lines)
    local box = dlg.summaryBox
    U.setWrappedText(box, table.concat(lines, "\n"), box.width)
end

-- The per-frame guard in front of that: no allocation and no string work while every value the
-- summary names is where it was. Cleared by nothing -- a layout writes the summary itself.
local function summaryMoved(dlg, a, b, c, d, e)
    if dlg.sumA == a and dlg.sumB == b and dlg.sumC == c and dlg.sumD == d and dlg.sumE == e then
        return false
    end
    dlg.sumA, dlg.sumB, dlg.sumC, dlg.sumD, dlg.sumE = a, b, c, d, e
    return true
end

-- One "label ... field" row: the field keeps the right edge and at most half the row, so a long
-- label at the largest UI font shrinks the field instead of painting over it. Returns the room
-- left for the label, which the paint fits its text into.
local function placeField(control, w, y, want)
    local width = math.max(60, math.min(want, math.floor((w - PAD * 3) / 2)))
    control:setWidth(width)
    control:setX(w - PAD - width)
    control:setY(y)
    return math.max(0, control.x - PAD * 2)
end

-- Item display: the localised engine name (C.itemLabel: getItemName, a car part's vehicle class
-- included) and the item script's inventory texture (ScriptManager.instance:FindItem ->
-- getNormalTexture; a script may ship none). Both are cached per fullType: a catalog reply must
-- not walk the script list again, and neither call belongs in a per-frame paint.

local itemName = C.itemLabel

-- The item's real English name, from the mod's own EN dictionary plus every activated MOD's own
-- EN ItemName.json, with a car part's vehicle class (C.ItemNames.label). Shown next to the
-- localised name (and searched) so a player on any language can find "Nails"; nil while the
-- index has no English for this type, and nil when English is the very string the localised
-- name already is. The index loads in frames, so the cache is dropped once its revision moves -
-- the window builds the rows of its pages again when it does (Panel:prerender), and nothing is
-- invented while the load is still running.
local itemBaseNames = {}
local baseRevision = -1
local function itemBaseName(fullType)
    -- the first row of the session starts the load; every later call is a plain state read
    Names.ensure()
    local revision = Names.revision or 0
    if revision ~= baseRevision then
        baseRevision = revision
        itemBaseNames = {}
    end
    local base = itemBaseNames[fullType]
    if base == nil then
        base = Names.label(fullType) or false
        itemBaseNames[fullType] = base
    end
    if not base or base == itemName(fullType) then return nil end
    return base
end

local itemTexture = U.itemTexture

local function drawIcon(el, tex, x, y, size)
    if tex then el:drawTextureScaled(tex, x, y, size, size, 1, 1, 1, 1) end
end

-- A picked or hovered row (or tile) is lit by the table's own band, and on that band the muted and
-- faint text tokens fall under 4.5:1: they read as the plain text token there instead.
local function litToken(lit, token)
    if lit and (token == "textFaint" or token == "textMuted") then return "text" end
    return token
end

-- Whether this server's world saves can be counted on to come (S.durableStatus().world.expected,
-- decided by the server: the engine saves on a timer, the save assist set it or is armed, or saves
-- were seen at a pace that is not overdue).
function W.worldSaveExpected(world)
    return type(world) == "table" and world.expected == true
end

-- Whether anything confirms transfers right now: a companion marker of this uptime the world file
-- has not replaced (world.lag: it has and the companion has not caught up, which a watch disabled
-- since no longer shows in its state), or the world-file source in use (or waiting out its grace)
-- on a server whose world saves come. The overview's "no save confirmation" item and the system
-- page's storage heading ask this.
function W.saveCovered(durable)
    if type(durable) ~= "table" then return false end
    local world = type(durable.world) == "table" and durable.world or nil
    if durable.seq ~= nil and not (world ~= nil and (world.state == "active" or world.lag == true)) then return true end
    return world ~= nil and (world.state == "active" or world.state == "waiting") and W.worldSaveExpected(world)
end

local function recoveryError(detail, recovery)
    if type(detail) ~= "table" or type(detail.reason) ~= "string" then return nil end
    local reason = getTextOrNull(T .. "Recovery_Reason_" .. detail.reason)
        or getTextOrNull(T .. "Admin_Rec_Reason_" .. detail.reason)
        or getText(T .. "Recovery_Reason_unavailable")
    local lines = { getText(T .. "Recovery_Refused", reason) }
    if type(detail.index) == "number" then
        lines[#lines + 1] = getText(T .. "Recovery_RefusedItem", tostring(detail.index))
    end
    if type(detail.mailId) == "string" then
        lines[#lines + 1] = getText(T .. "Recovery_SourceMail", detail.mailId)
    end
    if type(detail.opId) == "string" then
        lines[#lines + 1] = getText(T .. "Recovery_SourceOperation", detail.opId)
    end
    if type(detail.verdict) == "string" then
        local verdict = getTextOrNull(T .. "Admin_Rec_Verdict_" .. detail.verdict)
        if verdict then lines[#lines + 1] = getText(T .. "Recovery_SourceVerdict", verdict) end
    end
    -- Which save frees a transfer waiting on one. A companion marker of this uptime that keeps up,
    -- or the world-file source (active, or waiting out its grace) on a server whose world saves
    -- come, clears it with the next save. A companion that fell behind leaves the world-file source
    -- active, and that source's rules apply. That source on a server that never saves the world
    -- waits for the host to turn saving on, which needs no restart: the option when the assist
    -- never stepped in or put the original value back, the engine value (or the option off and on
    -- again) when someone changed what the assist set, since the assist leaves that alone. A
    -- disabled source only clears at a restart. A status from an older server without `world`: no
    -- marker ever ("missing") means a restart. A unit still in an unfinished transfer clears at
    -- login, so it keeps its own step.
    local step = detail.action
    local world = type(recovery) == "table" and type(recovery.world) == "table" and recovery.world or nil
    if step == "wait_save" and detail.reason ~= "unit_in_pending_operation" and type(recovery) == "table"
        and (recovery.durableSource ~= "companion" or (world ~= nil and world.state == "active")) then
        if world == nil then
            if recovery.durableStatus == "missing" then step = "wait_restart" end
        elseif world.state == "disabled" then
            step = "wait_restart"
        elseif (world.state == "active" or world.state == "waiting") and not W.worldSaveExpected(world) then
            step = (world.assist == "reverted" or world.assist == "external") and "wait_engine_save" or "wait_world_save"
        end
    end
    local action = type(step) == "string" and getTextOrNull(T .. "Recovery_Next_" .. step)
    if action then lines[#lines + 1] = action end
    return table.concat(lines, "\n")
end

-- shop.buy and mail.claim share one error key space (Shop_Error_<code>, timeout included); the
-- market's shared codes and the item menu's refusals end here too, so "not at a terminal" names
-- the way to the nearest one in this one place (ECNavigate, absent in the offline harness)
local function shopError(code, recovery, detail)
    if code == "forbidden" then return getText(T .. "Ent_Error_forbidden") end
    local explained = recoveryError(detail, recovery)
    if explained then return explained end
    if code == nil then code = "unknown" end
    if code == "recovery_pending" and type(recovery) == "table" then
        local open, maximum = tonumber(recovery.open), tonumber(recovery.max)
        if open and maximum and open >= maximum then
            return recoveryError({ reason = "pending_cap_unconfirmed", action = "wait_save" }, recovery)
        end
    end
    code = tostring(code)
    local s = getTextOrNull(T .. "Shop_Error_" .. code)
    if s and code == "not_at_terminal" and C.Navigate then return C.Navigate.withHint(s) end
    if s then return s end
    U.logUnknown("shop error", code)
    return getText(T .. "Shop_Error_unknown")
end

-- Why the shop will not buy a copy back: a Codec.stateCheck code (the Shop_Error_* refusal) or a
-- reason from Codec.isCanonical (Shop_NotNew_*); an unknown code reads as "not like new".
local function sellRefusalText(code)
    code = tostring(code or "other")
    return getTextOrNull(T .. "Shop_NotNew_" .. code) or getTextOrNull(T .. "Shop_Error_" .. code)
        or getText(T .. "Shop_NotNew_other")
end

-- The copies at the top level the shop will not take (shop.candidates refused = { [code] = n }):
-- a count, then one line per reason, the commonest first.
local function sellRefusedLines(refused, out)
    if type(refused) ~= "table" then return end
    local list, total = {}, 0
    for code, n in pairs(refused) do
        n = math.floor(tonumber(n) or 0)
        if n > 0 then
            list[#list + 1] = { code = tostring(code), n = n }
            total = total + n
        end
    end
    if total == 0 then return end
    EC.sortSafe(list, function(a, b)
        if a.n ~= b.n then return a.n > b.n end
        return a.code < b.code
    end)
    out[#out + 1] = getText(T .. "Shop_SellRefused", tostring(total))
    for _, r in ipairs(list) do
        out[#out + 1] = getText(T .. "Shop_SellRefusedLine", sellRefusalText(r.code), tostring(r.n))
    end
end

-- A unique item's own words (MinidoracatEconomy.v1.Client.registerItemView / registerRefusalText,
-- kept in C.itemViews / C.refusalTexts): each hook runs in pcall, and an error or an answer of the
-- wrong shape is no words at all, so the page falls back to its own.
local function hookFor(set, fullType)
    local fn = type(set) == "table" and type(fullType) == "string" and set[fullType] or nil
    return type(fn) == "function" and fn or nil
end

-- The lines a mod gives a listing row's `view` (the server's ext.view), or nil.
local function viewLines(fullType, view, row)
    local fn = type(view) == "table" and hookFor(C.itemViews, fullType) or nil
    if fn == nil then return nil end
    local ok, lines = pcall(fn, view, row)
    if not ok then EC.log("item view of " .. fullType .. " failed: " .. tostring(lines)) end
    if not ok or type(lines) ~= "table" then return nil end
    local out = {}
    for _, line in ipairs(lines) do
        if type(line) == "string" and line ~= "" then out[#out + 1] = line end
    end
    return #out > 0 and out or nil
end

-- unique_refused in the mod's own words (its detail travels as uniqueDetail), else the plain sentence.
local function uniqueRefusal(fullType, detail)
    local fn = hookFor(C.refusalTexts, fullType)
    if fn then
        local ok, s = pcall(fn, detail)
        if ok and type(s) == "string" and s ~= "" then return s end
        if not ok then EC.log("refusal text of " .. fullType .. " failed: " .. tostring(s)) end
    end
    return getText(T .. "Market_Reason_unique_refused")
end

-- market.* answers stack their own code space on top of the shop one: a listing error
-- (Market_Error_*), a whitelist refusal the picker also paints per row (Market_Reason_*), an
-- auction's own refusal (Auction_Error_*, e.g. currency_conflict on a held auction), then the
-- shared codes (not_at_terminal, account_frozen, insufficient_funds, timeout...).
-- Takes the whole reply, not just the code: price_range/bid_too_low/hours_range carry bounds.
local function marketError(args)
    local code = tostring((args and args.error) or "unknown")
    local explained = recoveryError(args and args.recoveryDetail, args and args.recovery)
    if explained then return explained end
    if code == "price_range" then
        return getText(T .. "Market_Error_price_range",
            amountText(args.min), amountText(args.max))
    end
    if code == "bid_too_low" then
        return getText(T .. "Market_Error_bid_too_low", amountText(args.min))
    end
    if code == "hours_range" then
        return getText(T .. "Market_Error_hours_range", tostring(args.min), tostring(args.max))
    end
    -- a whitelist refusal says which rule refused the item (Codec.check): the category a host can
    -- open is named, and a class that is never listed, an item the host excluded, a type another
    -- mod blocked or a unique type a buy order cannot take says so instead
    if code == "not_whitelisted" and args.rule == "category" and type(args.category) == "string" then
        return getText(T .. "Market_Reason_not_whitelisted_category", U.itemCategoryText(args.category))
    end
    local rule = args and args.rule
    if code == "not_whitelisted" and (rule == "fixed" or rule == "excluded" or rule == "blocked" or rule == "unique") then
        return getText(T .. "Market_Reason_not_whitelisted_" .. rule)
    end
    if code == "unique_refused" then return uniqueRefusal(args.item, args.uniqueDetail) end
    return getTextOrNull(T .. "Market_Error_" .. code) or getTextOrNull(T .. "Market_Reason_" .. code)
        or getTextOrNull(T .. "Auction_Error_" .. code) or shopError(code, args and args.recovery)
end

-- A history read is a read, never a claim: wallet.history / market.history / auction.history all
-- answer with the same kind of refusal, and "領取失敗" (the reward claim's wording) is not what
-- happened. `read_failed` is the file read itself; busy / server_busy are the "come back in a
-- moment" codes the admin pages already word, and an unknown code reads as the plain read
-- failure, the code in the log. Every one of them is retried by hand (Panel:onHistoryRetry),
-- never in a loop.
local function historyError(code)
    local key = tostring(code == nil and "unknown" or code)
    if key == "read_failed" then return getText(T .. "History_ReadFailed") end
    local s = getTextOrNull(T .. "Admin_Error_" .. key) or getTextOrNull(T .. "Market_Error_" .. key)
        or getTextOrNull(T .. "Shop_Error_" .. key)
    if s then return s end
    U.logUnknown("history error", key)
    return getText(T .. "History_ReadFailed")
end

-- A refused snapshot read (shop catalog, own listings): the shop's own wording of the code first
-- (Shop_Error_reply_too_large asks the player to tell an admin, not to narrow a filter the page
-- does not have), else the history wording.
local function readError(code)
    return getTextOrNull(T .. "Shop_Error_" .. tostring(code)) or historyError(code)
end

-- The lines a buy confirmation spends on the room the player has, from C.deliveryPreview. It is
-- a client-side estimate over the item's own weight: the server re-checks it before it debits
-- anything, and an item whose weight this client does not know says so instead of quoting a
-- number it invented. Being over the encumbrance limit is not a refusal - carrying too much is
-- the player's own business - so only what the container cannot hold is ever mailed.
local function capacityLines(out, preview)
    if preview == nil then return out end
    if preview.known ~= true then
        out[#out + 1] = getText(T .. "Delivery_Unknown")
        return out
    end
    -- a heavy item is carried in both hands, one per claim: the backpack numbers do not apply
    if preview.heavy == true then
        out[#out + 1] = getText(T .. (preview.handsBusy and "Delivery_HandsBusy" or "Delivery_Hands"))
        if preview.willMail == true then out[#out + 1] = getText(T .. "Delivery_WillMail") end
        return out
    end
    local qty = math.floor(tonumber(preview.qty) or 0)
    local fit = math.floor(tonumber(preview.fitQty) or 0)
    out[#out + 1] = detailLine("Delivery_Fits", getText(T .. "Delivery_FitsCount", tostring(fit), tostring(qty)))
    out[#out + 1] = detailLine("Delivery_Weight", getText(T .. "Delivery_WeightPair",
        string.format("%.1f", tonumber(preview.totalWeight) or 0),
        string.format("%.1f", math.floor((tonumber(preview.freeCapacity) or 0) * 10 + 1e-6) / 10)))
    local limit = tonumber(preview.encumbranceLimit)
    if limit ~= nil then
        out[#out + 1] = detailLine("Delivery_Carried", getText(T .. "Delivery_WeightPair",
            string.format("%.1f", tonumber(preview.carriedWeight) or 0), string.format("%.1f", limit)))
    end
    if preview.willMail == true then out[#out + 1] = getText(T .. "Delivery_WillMail") end
    return out
end

-- The item's state as the server previewed it (ECCodec Codec.preview: filtered, maxima from a
-- fresh copy), one translated token per fact in order of importance. Fluid names go through the
-- Fluid registry's own translated display name (Fluid.java:99, 324-326; FluidDefinitionScript.java:228),
-- fire modes through vanilla's ContextMenu_FireMode_* (ISInventoryPaneContextMenu.lua:1800).
-- `skipMeters` leaves out the facts stateMeters draws as bars, so a detail card says each once.
local function fluidName(st)
    local ok, name = pcall(function() return Fluid.Get(st.fluid):getDisplayName() end)
    if not ok or type(name) ~= "string" or name == "" then name = st.fluid end
    return name
end

local function stateTokens(st, skipMeters)
    local out = {}
    if type(st) ~= "table" then return out end
    local function add(key, ...) out[#out + 1] = getText(T .. key, ...) end
    local function int(v) return tostring(math.floor((tonumber(v) or 0) + 0.5)) end
    local bars = skipMeters == true
    if type(st.fluid) == "string" and st.fluid ~= "" and not (bars and tonumber(st.fluidCap)) then
        local name = fluidName(st)
        local amount = string.format("%.2f", tonumber(st.fluidL) or 0)
        if tonumber(st.fluidCap) then add("Market_State_Fluid", name, amount, string.format("%.2f", tonumber(st.fluidCap)))
        else add("Market_Fluid", name, amount) end
    end
    local food = type(st.food) == "table" and st.food or nil
    if food and food.stale then add("Market_State_Stale")
    elseif food and tonumber(food.freshDays) then add("Market_State_Fresh", string.format("%.1f", tonumber(food.freshDays))) end
    if tonumber(st.cond) and not (bars and tonumber(st.condMax)) then
        if tonumber(st.condMax) then add("Market_State_Condition", int(st.cond), int(st.condMax)) else add("Market_Condition", int(st.cond)) end
    end
    if not bars then
        if tonumber(st.head) and tonumber(st.headMax) then add("Market_State_Head", int(st.head), int(st.headMax)) end
        if tonumber(st.sharp) then add("Market_State_Sharpness", int(st.sharp)) end
        if tonumber(st.ammo) and tonumber(st.ammoMax) then add("Market_State_Rounds", int(st.ammo), int(st.ammoMax)) end
        if tonumber(st.uses) and tonumber(st.usesMax) then add("Market_State_Uses", int(st.uses), int(st.usesMax)) end
    end
    if st.battery == false then add("Market_State_NoBattery")
    elseif tonumber(st.power) and not bars then add("Market_State_Power", int(st.power)) end
    -- a hand-built radio's own readings (Codec.preview `radio`); a frequency reads in MHz as on
    -- the vanilla radio panel (stored in kHz)
    local radio = type(st.radio) == "table" and st.radio or nil
    if radio then
        if radio.highTier == true then add("Market_State_HighTier") end
        if tonumber(radio.reach) then add("Market_State_Reach", int(radio.reach)) end
        if tonumber(radio.bandMin) and tonumber(radio.bandMax) then
            add("Market_State_Band", string.format("%.1f", radio.bandMin / 1000), string.format("%.1f", radio.bandMax / 1000))
        end
        if tonumber(radio.drain) then add("Market_State_Drain", int(radio.drain)) end
        if tonumber(radio.loud) then add("Market_State_Loudness", string.format("%.1f", radio.loud)) end
    end
    if (tonumber(st.holes) or 0) > 0 then add("Market_State_Holes", int(st.holes)) end
    if (tonumber(st.patches) or 0) > 0 then add("Market_State_Patches", int(st.patches)) end
    if (tonumber(st.blood) or 0) > 0 then add("Market_State_Blood", int(st.blood)) end
    if (tonumber(st.dirt) or 0) > 0 then add("Market_State_Dirt", int(st.dirt)) end
    if (tonumber(st.wet) or 0) > 0 then add("Market_State_Wet", int(st.wet)) end
    if food and food.cooked then add("Market_State_Cooked") end
    if food and food.burnt then add("Market_State_Burnt") end
    if food and food.frozen then add("Market_State_Frozen") end
    if type(st.ingredients) == "table" and #st.ingredients > 0 then
        local names = {}
        for i, fullType in ipairs(st.ingredients) do names[i] = itemName(tostring(fullType)) end
        add("Market_State_Ingredients", table.concat(names, getText(T .. "Admin_Set_ListSep")))
    end
    if type(st.parts) == "table" and #st.parts > 0 then
        local names = {}
        for i, fullType in ipairs(st.parts) do names[i] = itemName(tostring(fullType)) end
        add("Market_State_Parts", table.concat(names, getText(T .. "Admin_Set_ListSep")))
    end
    if st.clip then add("Market_State_Magazine") end
    if st.chamber then add("Market_State_Chambered") end
    if st.jammed then add("Market_State_Jammed") end
    if type(st.fireMode) == "string" and st.fireMode ~= "" then
        add("Market_State_FireMode", getTextOrNull("ContextMenu_FireMode_" .. st.fireMode) or st.fireMode)
    end
    if (tonumber(st.repaired) or 0) > 0 then add("Market_State_Repaired", int(st.repaired)) end
    if (tonumber(st.headRepaired) or 0) > 0 then add("Market_State_HeadRepaired", int(st.headRepaired)) end
    if st.infected then add("Market_State_Infected") end
    if st.keyed then add("Market_State_Keyed") end
    if st.paired then add("Market_State_Paired") end
    if type(st.name) == "string" and st.name ~= "" then add("Market_State_Name", st.name) end
    return out
end

-- Second row line: the three most important tokens - a unique item's own lines (viewLines) first.
local function listingStatus(it, lines)
    local tokens = {}
    for _, line in ipairs(lines or {}) do tokens[#tokens + 1] = line end
    for _, token in ipairs(stateTokens(it.state)) do tokens[#tokens + 1] = token end
    if #tokens == 0 then return nil end
    return table.concat(tokens, " / ", 1, math.min(3, #tokens))
end

-- An item's own name with the title vanilla gave that copy (Codec.preview `title`: a magazine's
-- issue, a badge's owner) after it in brackets. The type's name stays first, so the row is still
-- filed under what the item is; a name another MOD or the player gave stays in the state line.
local function titledName(name, st)
    if type(st) == "table" and type(st.title) == "string" and st.title ~= "" then
        return getText(T .. "Market_Titled", name, st.title)
    end
    return name
end

-- The record window's full list, under its heading; food carries the escrow-ageing note.
local function stateLines(st, out)
    local tokens = stateTokens(st)
    if #tokens == 0 then return out end
    out[#out + 1] = getText(T .. "Market_State_Title")
    for i = 1, #tokens do out[#out + 1] = "  " .. tokens[i] end
    if type(st.food) == "table" then out[#out + 1] = getText(T .. "Market_State_FoodAging") end
    return out
end

-- The facts of the state that have a maximum, as detail-card meters ({ label, frac, value, token }):
-- condition, head, sharpness, fluid, rounds, uses, battery. stateTokens(st, true) is the rest.
local function stateMeters(st)
    local out = {}
    if type(st) ~= "table" then return out end
    local function int(v) return tostring(math.floor((tonumber(v) or 0) + 0.5)) end
    local function add(label, value, max, valueText)
        local frac = max > 0 and math.max(0, math.min(1, value / max)) or 0
        out[#out + 1] = { label = label, frac = frac, value = valueText,
            token = frac >= 0.6 and "positive" or (frac >= 0.3 and "warn" or "negative") }
    end
    local function pair(key, v, max)
        add(getText(T .. key), tonumber(v), tonumber(max), int(v) .. "/" .. int(max))
    end
    if tonumber(st.cond) and tonumber(st.condMax) then pair("Card_M_Cond", st.cond, st.condMax) end
    if tonumber(st.head) and tonumber(st.headMax) then pair("Card_M_Head", st.head, st.headMax) end
    if tonumber(st.sharp) then add(getText(T .. "Card_M_Sharp"), tonumber(st.sharp), 100, int(st.sharp) .. "%") end
    if type(st.fluid) == "string" and st.fluid ~= "" and tonumber(st.fluidCap) then
        add(fluidName(st), tonumber(st.fluidL) or 0, tonumber(st.fluidCap), string.format("%.2f/%.2f L",
            tonumber(st.fluidL) or 0, tonumber(st.fluidCap)))
    end
    if tonumber(st.ammo) and tonumber(st.ammoMax) then pair("Card_M_Rounds", st.ammo, st.ammoMax) end
    if tonumber(st.uses) and tonumber(st.usesMax) then pair("Card_M_Uses", st.uses, st.usesMax) end
    if st.battery ~= false and tonumber(st.power) then
        add(getText(T .. "Card_M_Power"), tonumber(st.power), 100, int(st.power) .. "%")
    end
    return out
end

-- Percentages the server quotes are applied the way the server applies them (round up, and a
-- listing fee is never zero unless the fee itself is switched off).
local function ceilPercent(value, percent)
    if percent <= 0 or value <= 0 then return 0 end
    return math.ceil(value * percent / 100)
end

local function listingFee(price, feePercent)
    if feePercent <= 0 or price <= 0 then return 0 end
    return math.max(1, ceilPercent(price, feePercent))
end

-- ---------- currencies ----------
-- The registered set in the server's own order. Every per-currency control, quote table and row
-- reads this one list: nothing here assumes the two built-in ids, and nothing picks "the first
-- currency a record happened to name".
local function currencyIds()
    local out = {}
    for _, cur in ipairs(C.currencies or {}) do
        if type(cur.id) == "string" and cur.id ~= "" then out[#out + 1] = cur.id end
    end
    if #out == 0 then
        for i = 1, #EC.CURRENCY_ORDER do out[i] = EC.CURRENCY_ORDER[i] end
    end
    return out
end

-- The currency a page starts on: survivor while it is registered, else the first registered one.
local function defaultCurrency()
    local ids = currencyIds()
    for _, want in ipairs(EC.CURRENCY_ORDER) do
        for _, id in ipairs(ids) do
            if id == want then return id end
        end
    end
    return ids[1]
end

-- A record without a currency is not silently read as the default one: it says it is unknown.
local function currencyLabel(id)
    if type(id) ~= "string" or id == "" then return getText(T .. "Market_CurrencyUnknown") end
    return C.currencyName(id)
end

-- An amount together with the currency it is in. nil is not zero: a quote that does not exist
-- says so instead of quoting a free item.
local function moneyText(amount, currency)
    local n = tonumber(amount)
    if n == nil then return getText(T .. "Shop_NoQuote") end
    return amountText(n) .. " " .. currencyLabel(currency)
end

-- The widest registered currency name: what a column or a sample is measured against.
local function currencySample()
    local widest = getText(T .. "Market_CurrencyUnknown")
    for _, id in ipairs(currencyIds()) do
        local name = currencyLabel(id)
        if textWidth(name) > textWidth(widest) then widest = name end
    end
    return widest
end

-- One sku's quote in one currency, or nil when that currency is not offered for it at all.
local function quoteOf(sku, currency)
    local prices = sku and sku.prices
    if type(prices) ~= "table" then return nil end
    local q = prices[currency]
    if type(q) ~= "table" then return nil end
    return q
end

-- One market row (browse page or own listings). `mine` is the page, `own` the seller test: the
-- browse page shows the player their own listing (so they see their price next to the others)
-- but offers Market_Own instead of a buy chip.
-- A lot of N identical items is one listing, and both listing tables carry a lot column of their
-- own, so the count is never repeated in the painted name (`Market_Lot` stays with the tables that
-- have no such column: the auction rows and the backpack picker).
local function lotText(qty)
    if qty <= 1 then return nil end
    return getText(T .. "Market_Lot", tostring(qty))
end

-- The English beside a market or auction row: the index's (itemBaseName, which names a car part's
-- vehicle class). The name the server filed the record under stands in only for a type the index
-- has no English for (furniture is named after its sprite), and never repeats the row's own name.
local function recordAltName(it, name)
    Names.ensure()
    if Names.english(it.item) then return itemBaseName(it.item) end
    local alt = it.name
    if type(alt) ~= "string" or alt == "" or alt == name then return nil end
    return alt
end

local function listingRow(it, username, mine)
    local price = tonumber(it.price) or 0
    local name = itemName(it.item)
    local alt = recordAltName(it, name)
    name = titledName(name, it.state)
    local lines = viewLines(it.item, it.view, it)
    local seller = tostring(it.seller or "")
    local own = mine or (username ~= nil and seller == username)
    -- every row, own or not, says how long it still runs in the one shape W.remainText gives
    local expires = tonumber(it.expiresAt)
    local expiresText = expires and W.remainText(expires - EC.now()) or "-"
    local qty = math.max(1, math.floor(tonumber(it.qty) or 1))
    local lot = lotText(qty)
    local currency = type(it.currency) == "string" and it.currency or nil
    -- A record the server cannot settle (its currency cannot be proven) is held, not priced at
    -- zero: buying it is off, the row says why, and pulling an own one back is still allowed.
    local blocked = type(it.blocked) == "string" and it.blocked ~= "" and it.blocked or nil
    return {
        id = it.id, item = it.item, seller = seller, price = price, currency = currency,
        currencyText = currencyLabel(currency), qty = qty,
        -- `nameText` is what the table paints (its lot column already carries the count); `lotName`
        -- is the one-line label a dialog needs, where there is no column to read the count from
        name = name, nameText = name, lotName = lot and (name .. " " .. lot) or name,
        altName = alt, texture = itemTexture(it.item),
        -- one item's own weight, as the server quoted it: the buy dialog's capacity estimate
        -- needs it, and an older reply that carries none must not be guessed at
        weight = tonumber(it.weight),
        -- `viewLines` are a unique item's own lines (cards and dialogs list them all), `stateText`
        -- the state alone for a dialog that lists those lines above it
        statusText = listingStatus(it, lines), stateText = listingStatus(it), viewLines = lines,
        state = it.state, priceText = amountText(price), expiresText = expiresText,
        own = own, mine = mine,
        blocked = blocked,
        -- the id of the one action button this row carries, or nil for a row that offers none
        -- (an own listing on the browse page, or a held one: the label is plain text instead)
        actionId = mine and "cancel" or ((not own and blocked == nil) and "buy" or nil),
        actionLabel = mine and getText(T .. "Market_Cancel")
            or (blocked and marketError({ error = blocked }))
            or (own and getText(T .. "Market_Own") or getText(T .. "Market_Buy")),
        actionToken = blocked and "warn" or nil,
    }
end

-- One auction row, painted by the very same ListingCell as a market listing. An auction runs
-- for hours, so the "ends" column is always a countdown; the current bid replaces the price
-- (an auction without a bid quotes its opening price instead) and the bid count is a column of
-- its own. That extra column costs the seller column: the seller shares the second line with
-- the item-state text, the way the buy dialog already names it.
-- `context` picks the action column: "browse" | "selling" | "bidding".
local function auctionRow(it, context)
    local start = tonumber(it.startPrice) or 0
    local bid = tonumber(it.bid)
    local bids = math.max(0, math.floor(tonumber(it.bids) or 0))
    local name = itemName(it.item)
    local alt = recordAltName(it, name)
    name = titledName(name, it.state)
    local seller = tostring(it.seller or "")
    local left = (tonumber(it.expiresAt) or 0) - EC.now()
    local ended = left <= 0
    local qty = math.max(1, math.floor(tonumber(it.qty) or 1))
    local lot = lotText(qty)
    local mine, leading = it.mine == true, it.leading == true
    local lines = viewLines(it.item, it.view, it)
    local status = listingStatus(it, lines)
    local sub = status
    if context ~= "selling" then
        sub = getText(T .. "Market_BuyFrom", seller)
        if status then sub = sub .. " - " .. status end
    end
    -- The action column: the one button this row offers the player, or - when there is nothing
    -- to press - the state of this auction for them as plain text. `actionId` is what the row
    -- button reports back (Panel:onAuctionAction); nil means no button at all.
    local canBid, label, token, off = false, nil, "textFaint", false
    local actionId, state = nil, nil
    if context == "selling" then
        -- an own auction may be pulled back only while nobody has bid on it (the server refuses
        -- `has_bids` too): the button stays on the row, disabled, so it still says why
        label, off, actionId = getText(T .. "Auction_CancelTitle"), bids > 0, "acancel"
    elseif context == "bidding" then
        -- the player is already in this auction: whether they lead is a state, and it belongs on
        -- the row's own second line - the button is the raise they may still press
        canBid = not ended
        state = leading and getText(T .. "Auction_Leading") or getText(T .. "Auction_Outbid")
        if canBid then
            label, actionId = getText(T .. "Auction_Raise"), "bid"
        else
            label, token = getText(T .. "Auction_Ended"), "warn"
        end
    elseif mine then
        label = getText(T .. "Auction_Own")
    elseif ended then
        label, token = getText(T .. "Auction_Ended"), "warn"
    elseif leading then
        label, token = getText(T .. "Auction_Leading"), "positive"
    else
        canBid, label, actionId = true, getText(T .. "Auction_Bid"), "bid"
    end
    -- An auction the server cannot settle (its currency cannot be proven, or the leading bid
    -- disagrees with it) is held: no bid may be placed on it, and the row says so instead of
    -- offering a price of zero. Pulling an own one back stays where it was.
    local blocked = type(it.blocked) == "string" and it.blocked ~= "" and it.blocked or nil
    if blocked and context ~= "selling" then
        canBid, actionId = false, nil
        label, token = marketError({ error = blocked }), "warn"
    end
    if state ~= nil then sub = sub and (sub .. " - " .. state) or state end
    return {
        id = it.id, item = it.item, seller = seller, qty = qty,
        currency = type(it.currency) == "string" and it.currency or nil,
        currencyText = currencyLabel(it.currency),
        price = bid or start, startPrice = start, bid = bid, bids = bids,
        minNext = math.max(1, math.floor(tonumber(it.minNext) or start)),
        mine = mine, leading = leading, ended = ended, canBid = canBid,
        name = name, nameText = lot and (name .. " " .. lot) or name,
        altName = alt, texture = itemTexture(it.item), statusText = sub, state = it.state,
        stateText = listingStatus(it), viewLines = lines,
        priceText = bid and amountText(bid) or getText(T .. "Auction_StartsAt", amountText(start)),
        bidsText = bids > 0 and tostring(bids) or getText(T .. "Auction_NoBids"),
        bidsToken = bids > 0 and "accent" or "textFaint",
        expiresText = ended and getText(T .. "Auction_Ended")
            or getText(T .. "Auction_Ends_In", W.remainText(left)),
        expiresToken = ended and "warn" or "textFaint",
        blocked = blocked,
        actionId = actionId,
        actionLabel = label, actionToken = token, actionOff = off,
    }
end

-- A map leaves without the markers drawn on it (EC.isMapType; owner decision 2026-10-14). The
-- listing, auction and buy-order dialogs ask before one goes. `groups` are the backpack groups
-- this press hands over ({ item = fullType, itemIds = {...} }, a candidate row): when they hold
-- maps the dialog has not warned about yet, this returns the text (the dialog shows it and sends
-- nothing) and remembers those maps, so pressing again goes; handing over other maps -- or no map
-- in between -- asks again. No map: nil.
function W.mapWarning(dlg, groups)
    local maps = {}
    for _, g in ipairs(groups) do
        if type(g) == "table" and type(g.item) == "string" and EC.isMapType(ScriptManager.instance:FindItem(g.item)) then
            maps[#maps + 1] = g.item .. "#" .. tostring(g.itemIds and g.itemIds[1])
        end
    end
    local key = #maps > 0 and table.concat(maps, ",") or nil
    if key == dlg.mapWarned then return nil end
    dlg.mapWarned = key
    return key and getText(T .. "Market_MapMarkings") or nil
end

-- One backpack candidate. The tile itself only has room for the name, so everything else the
-- player may want (the script name, the category the whitelist goes by, the item-state line, and
-- the server's refusal when the item may not be listed) is joined once here for the picker's
-- status line. A refusal leads: the line may be cut, and why the item cannot go (and what to do
-- about it) is what counts.
local function candidateRow(it)
    local ok = it.ok == true
    local name = titledName(itemName(it.item), it.state)
    local alt = itemBaseName(it.item)
    local status = listingStatus(it)
    local category = type(it.category) == "string" and it.category ~= "" and it.category or nil
    local reason = nil
    if not ok then
        reason = marketError({ error = it.reason, rule = it.rule, category = category, item = it.item,
            uniqueDetail = it.uniqueDetail })
    end
    -- the server merges same-state stacks into one row: itemIds is the whole lot
    local ids = type(it.itemIds) == "table" and it.itemIds or { it.itemId }
    local count = math.max(1, math.floor(tonumber(it.count) or #ids))
    local lot = lotText(count)
    local detail = alt and getText(T .. "Paren", name, alt) or name
    if lot then detail = lot .. " " .. detail end
    -- a category refusal already names the category up front
    if category and not (reason and it.rule == "category") then
        detail = detail .. " - " .. detailLine("Market_Category", U.itemCategoryText(category))
    end
    if status then detail = detail .. " - " .. status end
    if reason then detail = reason .. " - " .. detail end
    -- the server says where an equipped refusal is (Mk.candidates): written on the tile, so a worn
    -- shirt and a held axe read as such without hovering them
    local tag = (it.equipped == "worn" or it.equipped == "hand") and getText(T .. "Market_Tag_" .. it.equipped) or nil
    local row = {
        itemId = it.itemId, itemIds = ids, count = count, item = it.item, ok = ok, unique = it.unique == true, listingOnly = it.listingOnly == true,
        name = name, altName = alt, texture = itemTexture(it.item), state = it.state,
        qtyText = lot, detailText = detail, tagText = tag, category = category,
        -- listing requests (ECListingActions): whether a request could open this blocked item, and
        -- its newest case; the tile names that case where no equipped tag stands
        requestable = it.requestable == true, requestReason = it.requestReason,
        application = type(it.application) == "table" and it.application or nil,
    }
    if W.requestRow(row) then
        row.requestTag = W.requestTag(row.application)
        if tag == nil then row.tagText, row.tagToken = row.requestTag, "accent" end
    end
    return row
end

-- A blocked backpack row the listing requests answer for (a request could open it, or it has a
-- case), while the server's requests are open. Picking one opens its request (Panel:onCandidate).
function W.requestRow(e)
    return e ~= nil and not e.ok and (e.requestable == true or e.application ~= nil) and C.listingOpen()
end

-- The short state of a case (a public row, or nil for none): "Pending - 3 people", "Denied".
function W.requestTag(c)
    if type(c) ~= "table" then return getText(T .. "Request_Status_none") end
    local status = getText(T .. "Request_Status_" .. tostring(c.status))
    if c.status ~= "pending" then return status end
    return getText(T .. "Request_Join", status,
        getText(T .. "Request_People", tostring(math.floor(tonumber(c.supporters) or 0))))
end

-- "UTC+08:00": an offset in minutes, beside a real-world clock time.
local function zoneText(offsetMin)
    local off = offsetMin or 0
    local abs = math.abs(off)
    return "UTC" .. (off < 0 and "-" or "+") .. U.pad2(math.floor(abs / 60)) .. ":" .. U.pad2(abs % 60)
end

-- Whether the shop is buying back in this currency at all right now: the server-wide switch and
-- this currency's own cap block are both open. A sku's own direction is its quote's `buyback`,
-- read beside this; the row and the page's row filter ask the same question this one way.
local function buybackOpen(buyback, currency)
    if type(buyback) ~= "table" or buyback.enabled ~= true or type(buyback.byCurrency) ~= "table" then
        return false
    end
    local by = buyback.byCurrency[currency]
    return type(by) == "table" and by.enabled == true
end

-- Single O(1) truth for one SKU's buyback state in `currency` (parses the short `bs` once via
-- ECBuybackSchedule.next, never per frame). Priority: buyback switches -> personal coin room
-- below 1 lot -> server coin room below 1 lot -> SKU share room 0 (scheduled next/next-reward-day
-- or unscheduled full) -> open (scheduled next/all-open or unscheduled plain).
local function buybackInfo(args)
    local bid = tonumber(args.bid)
    local cur = args.currency
    local bb = type(args.buyback) == "table" and args.buyback or nil
    local by = bb ~= nil and type(bb.byCurrency) == "table" and bb.byCurrency[cur] or nil
    local open = buybackOpen(bb, cur)
    local acctRem = tonumber(args.accountRemaining)
    if acctRem == nil and type(by) == "table" then acctRem = tonumber(by.accountRemaining) end
    local srvRem = tonumber(args.serverRemaining)
    if srvRem == nil and type(by) == "table" then srvRem = tonumber(by.serverRemaining) end
    local skuRem = tonumber(args.skuRemaining)
    local resetMin = tonumber(args.resetMinute)
    local zoneMin = tonumber(args.zoneMinutes)
    local B = EC.BuybackSchedule
    local resetClock = nil
    if resetMin ~= nil and B ~= nil and type(B.time) == "function" then
        resetClock = B.time(resetMin)
    end
    local count, nextClock, nextQty, nextDay = nil, nil, nil, false
    local bs = args.bs
    if bs ~= nil and B ~= nil and type(B.next) == "function" then
        count, nextClock, nextQty, nextDay = B.next(bs)
    end
    local random = B and B.isRandom(bs)
    local scheduled = count ~= nil or random == true
    nextDay = nextDay == true
    local qtyNum = tonumber(nextQty)
    local hasNext = type(nextClock) == "string" and nextClock ~= "" and qtyNum ~= nil and qtyNum > 0
    local qtyStr = hasNext and tostring(math.floor(qtyNum)) or nil
    local out = {
        open = open,
        canSell = false,
        code = "open",
        token = "textMuted",
        text = nil,
        textWithZone = nil,
        shortText = nil,
        hasTime = false,
        scheduled = scheduled,
        hasNext = hasNext,
        nextClock = hasNext and nextClock or nil,
        nextQty = hasNext and math.floor(qtyNum) or nil,
        nextDay = nextDay,
        resetClock = resetClock,
        zoneMinutes = zoneMin,
        accountRemaining = acctRem,
        serverRemaining = srvRem,
        skuRemaining = skuRem,
    }
    if not open then
        local paused = bb == nil or bb.enabled ~= true
        out.code = paused and "paused" or "currency_off"
        out.token = "warn"
        out.text = paused and getText(T .. "Shop_BuybackPaused")
            or getText(T .. "Shop_BuybackOffCurrency", currencyLabel(cur))
    elseif acctRem ~= nil and bid ~= nil and bid > 0 and acctRem < bid then
        out.code = "account_cap"
        out.token = "warn"
        local amt = moneyText(acctRem, cur)
        if resetClock ~= nil then
            out.text = getText(T .. "Shop_BuybackAccountShort", amt, resetClock)
            out.hasTime = true
        else
            out.text = getText(T .. "Shop_Error_buyback_cap_account", amt)
        end
        out.shortText = getText(T .. "Shop_BuybackRowAccount")
    elseif srvRem ~= nil and bid ~= nil and bid > 0 and srvRem < bid then
        out.code = "server_cap"
        out.token = "warn"
        local amt = moneyText(srvRem, cur)
        if resetClock ~= nil then
            out.text = getText(T .. "Shop_BuybackServerShort", amt, resetClock)
            out.hasTime = true
        else
            out.text = getText(T .. "Shop_Error_buyback_cap_server", amt)
        end
        out.shortText = getText(T .. "Shop_BuybackRowServer")
    elseif random then
        if skuRem and skuRem > 0 then
            out.canSell = true
            out.text = getText(T .. (bs == B.RANDOM_MORE and "Shop_RandOpen" or "Shop_RandFinalOpen"))
            out.shortText = out.text
        elseif bs == B.RANDOM_MORE then
            out.code, out.token = "random_wait", "warn"
            out.text = getText(T .. "Shop_RandMore")
            out.shortText = getText(T .. "Shop_RandWait")
        else
            out.code, out.token = "random_done", "warn"
            out.text = getText(T .. "Shop_RandLast")
            out.shortText = getText(T .. "Shop_RandDone")
        end
    elseif skuRem ~= nil and skuRem <= 0 then
        out.token = "warn"
        if scheduled and hasNext and not nextDay then
            out.code = "batch_full"
            out.text = getText(T .. "Shop_BuybackClosedNext", nextClock, qtyStr)
            out.shortText = getText(T .. "Shop_BuybackRowClosedNext", nextClock, qtyStr)
            out.hasTime = true
        elseif scheduled and hasNext and nextDay then
            out.code = "day_full_next_day"
            out.text = getText(T .. "Shop_BuybackFullNextDay", nextClock, qtyStr)
            out.shortText = getText(T .. "Shop_BuybackRowNextDay", nextClock, qtyStr)
            out.hasTime = true
        else
            out.code = "day_full"
            if resetClock ~= nil then
                out.text = getText(T .. "Shop_BuybackFull", resetClock)
                out.hasTime = true
            else
                out.text = getText(T .. "Shop_BuybackRowFull")
            end
            out.shortText = getText(T .. "Shop_BuybackRowFull")
        end
    else
        out.canSell = true
        if scheduled and hasNext and not nextDay then
            out.code = "open_next"
            out.token = "accent"
            out.text = getText(T .. "Shop_BuybackNext", nextClock, qtyStr)
            out.shortText = getText(T .. "Shop_BuybackRowNext", nextClock, qtyStr)
            out.hasTime = true
        elseif scheduled then
            out.code = "open_all"
            out.token = "textMuted"
            out.text = getText(T .. "Shop_BuybackAllOpen")
        end
    end
    if out.text ~= nil then
        if out.hasTime and zoneMin ~= nil then
            out.textWithZone = getText(T .. "Paren", out.text, zoneText(zoneMin))
        else
            out.textWithZone = out.text
        end
    end
    return out
end

-- One catalog row, in the currency the page is trading in: every string the cell paints is built
-- here (they change with the snapshot, never per frame), `buyMax` keeps the number the buy dialog
-- clamps its count with and `usedText` what this account has bought against the cap (nil when the
-- snapshot does not say -- unknown, never 0). `buyback` is the snapshot's own buyback block, so
-- the per-currency switch and the shared unit quota are read from the server, never inferred
-- from a price.
--
-- A sku that is not quoted in this currency is not free and not zero: it has no price at all, its
-- buy button is closed and the row says so. The quotes it does carry are named on the second line,
-- so both prices are readable without switching the page first.
--
-- A sku the admin took off the shelf (enabled = false) sells in no currency, whatever its quotes
-- still hold, and carries a "buyback only" tag with its bid on the second line; its buyback is
-- untouched (ECShop: the sale switch closes the way in only), so on the page it is a sell-only row.
--
-- A server-wide row never says what the server has sold of it: `perPlayerCap` / `mine` are this
-- account's own daily limit and count, `used` its count on any other row. One restocked at random
-- hours (`rs`: more today, or not) has no daily total either, only what is on the shelf now.
local function shopRow(it, currency, buyback, snap)
    local cap = tonumber(it.dailyCap) or 0
    local remaining = tonumber(it.remaining)
    local rs, each, mine = tonumber(it.rs), tonumber(it.perPlayerCap) or 0, tonumber(it.mine)
    -- Three cap modes share this one column, and the scope is what says which sentence "used
    -- up" is: a per-day count (this account's or the whole server's) or one that never resets.
    -- A snapshot without this account's own count has none to show, and none is not zero.
    local scope = it.dailyCapScope
    scope = (scope == "global" or scope == "server") and "global"
        or (scope == "lifetime" and "lifetime" or "player")
    local used = tonumber(it.used)
    if scope == "global" then used = mine end
    local own = each > 0 and math.max(0, each - (mine or 0)) or nil
    local capped = own == 0
    if own and cap == 0 and rs == nil then
        -- no total to share, only a limit for each player: exactly a per-player daily cap
        cap, scope, remaining, own = each, "player", own, nil
    end
    -- What closes the sale, as the server's own refusal code. The player's own limit comes first:
    -- nothing that arrives later today lifts it.
    local left = remaining or (cap > 0 and cap or nil)
    local waiting = left ~= nil and left <= 0 and rs == EC.BuybackSchedule.RANDOM_MORE
    local shut = nil
    if capped then shut = "player_cap"
    elseif left ~= nil and left <= 0 then
        shut = waiting and "restock_wait"
            or (scope == "lifetime" and "lifetime_cap" or "daily_cap")
    end
    -- The column is scope-agnostic ("left"): the count alone, the cap and the scope sentence go to
    -- the record (remainFull) and the buy dialog's spec, and a used-up share is the row's own
    -- disabled button rather than a sentence squeezed into the column.
    local remainText, remainToken = getText(T .. "Shop_Unlimited"), "textMuted"
    local remainFull = remainText
    if left ~= nil then
        remainText = tostring(math.max(0, left))
        if left > 0 then
            remainFull = rs and getText(T .. "Card_Lots", remainText) or (remainText .. " / " .. tostring(cap))
        elseif waiting then remainFull = getText(T .. "Shop_ShelfEmpty")
        elseif rs then remainFull = getText(T .. "Shop_DoneButton")
        else remainFull = getText(T .. (scope == "lifetime" and "Shop_SoldOutLifetime" or "Shop_SoldOut")) end
        remainToken = left <= 0 and "textFaint" or "text"
    end
    local qty = tonumber(it.qty) or 1
    local delisted = it.enabled == false
    local q = quoteOf(it, currency)
    local price = q and tonumber(q.price) or nil
    if delisted then price = nil end
    local hasQuote = price ~= nil and q.enabled ~= false
    local bid = q and tonumber(q.bidPrice) or nil
    -- the buyback of this currency: the sku's own direction switch, the server-wide switch and
    -- this currency's own cap block all have to be open
    local canBuyback = q ~= nil and q.buyback == true and bid ~= nil
    local open = canBuyback and buybackOpen(buyback, currency)
    local bbCap = tonumber(it.buybackCap) or 0
    local bbRem = tonumber(it.buybackRemaining)
    local bbBs = it.bs
    local meta = type(snap) == "table" and snap or C.shop
    local bbReset = type(meta) == "table" and tonumber(meta.resetMinute) or nil
    local bbZone = type(meta) == "table" and tonumber(meta.zoneMinutes) or nil
    local bbState = nil
    if canBuyback then
        bbState = buybackInfo({
            bid = bid, currency = currency, buyback = buyback, skuRemaining = bbRem,
            bs = bbBs, resetMinute = bbReset, zoneMinutes = bbZone,
        })
    end
    -- a delisted buyback-only row has no purchase allowance: show its buyback share room instead
    if delisted then
        shut = nil
        if canBuyback and bbRem ~= nil then
            local room = math.max(0, math.floor(bbRem))
            remainText = tostring(room)
            remainToken = room <= 0 and "warn" or "text"
            remainFull = bbCap > 0 and (remainText .. " / " .. tostring(bbCap)) or remainText
        elseif canBuyback and bbCap <= 0 then
            remainText, remainToken, remainFull = getText(T .. "Shop_Unlimited"), "textMuted", getText(T .. "Shop_Unlimited")
        else
            remainText, remainToken, remainFull = "-", "textFaint", "-"
        end
    end
    -- every other currency this sku quotes, named on the second line
    local alt, quotes = {}, {}
    for _, id in ipairs(currencyIds()) do
        local other = quoteOf(it, id)
        local otherPrice = other and tonumber(other.price) or nil
        if otherPrice ~= nil then
            quotes[#quotes + 1] = { currency = id, price = otherPrice,
                bidPrice = tonumber(other.bidPrice), enabled = other.enabled ~= false and not delisted,
                buyback = other.buyback == true }
            if id ~= currency and other.enabled ~= false and not delisted then
                alt[#alt + 1] = currencyLabel(id) .. " " .. amountText(otherPrice)
            end
        end
    end
    local qtyText = getText(T .. "Shop_QtyPer", tostring(qty))
    -- a cap that never resets is the unusual one, and the numeric column has no room to say so:
    -- the row names it on the same line the lot size is read on
    if cap > 0 and scope == "lifetime" then
        qtyText = qtyText .. "   " .. getText(T .. "Shop_Scope_lifetime")
    end
    if #alt > 0 then qtyText = qtyText .. "   " .. getText(T .. "Shop_AltQuote", table.concat(alt, "  ")) end
    -- a buyback-only row has no lot to buy: its second line is what the shop pays for one
    if delisted then qtyText = getText(T .. "Shop_BidLine", moneyText(bid, currency)) end
    local tagText = delisted and getText(T .. "Shop_Tag_BuybackOnly") or nil
    -- a row with a send name (ECShop `name`) is read by that name with the item's own name beside
    -- it, so the player sees both what arrives and what it really is; otherwise as before
    local sent = type(it.name) == "string" and it.name ~= "" and it.name or nil
    return {
        id = it.id, item = it.item, qty = qty, price = price, hasQuote = hasQuote, delisted = delisted,
        -- the detail window's status line: why a row with a sell button has no buy button
        statusText = delisted and getText(T .. "Shop_DelistedNote") or nil,
        dailyCap = cap, dailyCapScope = scope,
        -- whose count this cap is, and how much of it this account has spent: the detail window
        -- and the buy dialog both read these, so the sentence is built once
        capScopeText = getText(T .. "Shop_Scope_" .. scope),
        usedText = used and tostring(math.floor(used)) or nil,
        -- left: what is on the shelf (nil = no cap); own: what this account may still buy of it
        left = left and math.max(0, math.floor(left)), own = own, each = own and each or nil,
        buyMax = left and own and math.min(left, own) or left or own,
        shut = shut, soldOut = shut ~= nil, currency = currency, restocks = rs ~= nil, waiting = waiting,
        restockText = rs and getText(T .. (rs == EC.BuybackSchedule.RANDOM_MORE and "Shop_RestockMore"
            or "Shop_RestockLast")) or nil,
        currencyText = currencyLabel(currency), quotes = quotes,
        name = sent or itemName(it.item), altName = sent and itemName(it.item) or itemBaseName(it.item),
        texture = itemTexture(it.item),
        qtyText = qtyText,
        -- one item's own weight as the catalog quoted it: what the buy dialog estimates the
        -- backpack room with. An older snapshot carries none, and none is not zero.
        weight = tonumber(it.weight),
        priceText = delisted and "-"
            or (price ~= nil and amountText(price) or getText(T .. "Shop_NoQuote")),
        remainText = remainText, remainToken = remainToken, remainFull = remainFull,
        tagText = tagText, tagW = tagText and textWidth(tagText) or 0,
        buyLabel = getText(T .. (shut == nil and "Shop_Buy" or shut == "player_cap" and "Shop_FullButton"
            or shut == "restock_wait" and "Shop_WaitButton" or rs and "Shop_DoneButton" or "Shop_SoldOutButton")),
        -- Keep the configured price visible while the server-wide switch pauses buyback.
        bidPrice = bid, buyback = canBuyback, buybackOpen = open,
        buybackCap = bbCap, buybackRemaining = bbRem,
        buybackBs = bbBs, buybackReset = bbReset, buybackZone = bbZone,
        buybackState = bbState,
        buybackCanSell = bbState ~= nil and bbState.canSell == true,
        buybackAcct = bbState and bbState.accountRemaining or nil,
        buybackServer = bbState and bbState.serverRemaining or nil,
        buybackStatusText = bbState and bbState.text or nil,
        buybackStatusWithZone = bbState and bbState.textWithZone or nil,
        buybackStatusToken = bbState and bbState.token or nil,
        buybackHasTime = bbState ~= nil and bbState.hasTime == true,
        buybackRowText = bbState and bbState.shortText or nil,
        buybackRowToken = bbState and bbState.token or nil,
        sellLabel = getText(T .. "Shop_Sell", bid ~= nil and amountText(bid) or getText(T .. "Shop_NoQuote")),
    }
end

-- What limits a purchase of this row, a line each: the record and the buy dialog's reader both
-- spell it out, because the row's column only holds a count.
local function shopLimitLines(row, out)
    if row.buyMax == nil then return end
    out[#out + 1] = detailLine("Shop_CapScope", row.capScopeText)
    if row.usedText then out[#out + 1] = detailLine("Shop_Used", row.usedText) end
    if row.each then out[#out + 1] = detailLine("Shop_Each", getText(T .. "Shop_EachValue", tostring(row.each))) end
    if row.restockText then out[#out + 1] = detailLine("Shop_Restock", row.restockText) end
end

-- Shop row: icon + name (and the "buyback only" tag) over "N per lot", the unit price, what the
-- cap has left, and the row's one action button: buy ("sold out" and shut once the share is
-- spent), or sell on a delisted buyback-only row; a listed buyback sku sells from its record card
-- (UI redesign 2026-12-11: one button per row). The row body
-- itself only selects and reads: ECRowActions owns those buttons, so a press is a press and never
-- a hit-tested area of the row. Column edges come from Panel:layout (list.cols) and
-- `list.buyDisabled` closes both buttons while the write gate is shut (frozen account, no
-- terminal within reach, a write in flight).
local ShopCell = ISPanel:derive("MinidoracatEconomyShopCell")

function ShopCell:render()
    local e = self.entry
    if not e then return end
    local cols = self.list.cols
    local h = self.height
    local lit = rowBackground(self)
    drawIcon(self, e.texture, cols.icon, math.floor((h - ITEM_ICON) / 2), ITEM_ICON)
    local half = math.floor(h / 2)
    local nameW = e.tagText and math.max(0, cols.nameW - e.tagW - 8) or cols.nameW
    local nameText = fitText(e.name, nameW)
    local nameY = half - fontH.small - 2
    text(self, nameText, cols.name, nameY, "text")
    local altX = cols.name + textWidth(nameText) + 8
    if e.tagText then
        text(self, e.tagText, altX, nameY, "warn")
        altX = altX + e.tagW + 8
    end
    if e.altName then
        local altW = cols.name + cols.nameW - altX
        if altW > 20 then text(self, fitText(e.altName, altW), altX, nameY, litToken(lit, "textFaint")) end
    end
    local subW = cols.nameW
    if e.buybackRowText then
        local bw = math.min(textWidth(e.buybackRowText), math.floor(cols.nameW * 0.65))
        local bText = fitText(e.buybackRowText, bw)
        textRight(self, bText, cols.name + cols.nameW, half + 2, litToken(lit, e.buybackRowToken or "textMuted"))
        subW = math.max(0, subW - textWidth(bText) - 8)
    end
    text(self, fitText(e.qtyText, subW), cols.name, half + 2, litToken(lit, "textFaint"))
    local ty = math.floor((h - fontH.small) / 2)
    textRight(self, e.priceText, cols.priceR, ty, e.hasQuote and "accent" or litToken(lit, "textFaint"))
    local coinX = cols.priceR - textWidth(e.priceText) - COIN_SMALL - 4
    if e.hasQuote and coinX > cols.name + cols.nameW then
        drawCoin(self, e.currency, coinX, math.floor((h - COIN_SMALL) / 2), COIN_SMALL)
    end
    textRight(self, e.remainText, cols.remainR, ty, litToken(lit, e.remainToken))
    local chipY, chipH = math.floor((h - CHIP_H) / 2), CHIP_H
    R.begin(self)
    if not e.delisted then
        R.put(self, "buy", e.buyLabel, cols.buyX, chipY, cols.buyW, chipH,
            self.list.buyDisabled ~= true and not e.soldOut and e.hasQuote)
    elseif e.buyback then
        local sellBtn = R.put(self, "sell", e.sellLabel, cols.buyX, chipY, cols.buyW, chipH,
            e.buybackCanSell == true and self.list.buyDisabled ~= true)
        if not sellBtn.autoTooltip then
            sellBtn.tooltip = (e.buybackCanSell ~= true) and (e.buybackStatusWithZone or e.buybackStatusText) or nil
        end
    end
    R.finish(self)
end

-- Mailbox row: icon + name x count over its source and the letter's weight, the timestamp, and
-- the row's own claim button. A click on the row body only reads it (reading a record must never
-- take anything);
-- the button is the one claim path a single letter has, and the toolbar's own chip claims every
-- ready letter at once. Every listed letter is claimable: the server either delivers a letter,
-- leaves it exactly where it was, or splits off the part it confirmed into its own claimed
-- child - so a row is never a locked one and never a silently emptied one.
local MailCell = ISPanel:derive("MinidoracatEconomyMailCell")

function MailCell:render()
    local e = self.entry
    if not e then return end
    local cols = self.list.cols
    local h = self.height
    local lit = rowBackground(self)
    drawIcon(self, e.texture, cols.icon, math.floor((h - ITEM_ICON) / 2), ITEM_ICON)
    local half = math.floor(h / 2)
    local faint = lit and "text" or "textFaint"
    local nameText = fitText(e.nameText, cols.nameW)
    text(self, nameText, cols.name, half - fontH.small - 2, "text")
    if e.altName then
        local altX = cols.name + textWidth(nameText) + 8
        local altW = cols.name + cols.nameW - altX
        if altW > 20 then text(self, fitText(e.altName, altW), altX, half - fontH.small - 2, faint) end
    end
    -- the letter's weight closes the source line, so a row says before any press whether it
    -- will fit; the source gives way to it, never the other way round
    local fromW = cols.nameW
    if e.weightText then
        textRight(self, e.weightText, cols.name + cols.nameW, half + 2, faint)
        fromW = math.max(0, fromW - textWidth(e.weightText) - 8)
    end
    text(self, fitText(e.fromText, fromW), cols.name, half + 2, faint)
    textRight(self, e.timeText, cols.timeR, math.floor((h - fontH.small) / 2), faint)
    R.begin(self)
    local claim = R.put(self, "claim", e.claimLabel, cols.claimX, math.floor((h - CHIP_H) / 2), cols.claimW,
        CHIP_H, e.claimable == true and self.list.actionDisabled ~= true)
    -- away from a terminal the shut button says where to go (Panel:prerender sets the hint)
    if not claim.autoTooltip then claim.tooltip = self.list.actionHint end
    R.finish(self)
end

-- Statement row (the wallet ledger): time, kind, counterparty, note, amount, balance and -- only
-- while a listed row was rolled back -- the status column, plus the selection band every table in
-- this window carries. A fee or tax rides on the note as a muted "(incl. fee N)" instead of a
-- column of its own; the row's record still names it on a line of its own. The text columns truncate,
-- so their fitted text is cached per row and per column width instead of measured again on every
-- frame of every visible row.
local StatementCell = ISPanel:derive("MinidoracatEconomyPlayerStatementCell")

function StatementCell:render()
    local e = self.entry
    if not e then return end
    local cols = self.list.cols
    local h = self.height
    if self.descEntry ~= e or self.descBudget ~= cols.descW or self.timeBudget ~= cols.timeW
        or self.kindBudget ~= cols.kindW or self.partyBudget ~= cols.partyW then
        self.descEntry, self.descBudget, self.timeBudget, self.kindBudget = e, cols.descW, cols.timeW, cols.kindW
        self.partyBudget = cols.partyW
        -- the fee note keeps its own fainter token only while the whole of it fits after the
        -- note; otherwise the two are cut as one line (the record window spells both out)
        local budget = cols.descW or 0
        if e.feeNote ~= "" and textWidth(e.note .. e.feeNote) <= budget then
            self.descText, self.feeX = e.note, textWidth(e.note)
        else
            self.descText, self.feeX = fitText(e.note .. e.feeNote, budget), nil
        end
        self.timeText = cols.compact and fitText(e.time, cols.timeW) or e.time
        self.kindText = fitText(e.kindText, cols.kindW or 0)
        self.partyText = fitText(e.party, cols.partyW or 0)
    end
    local lit = rowBackground(self)
    local ty = math.floor((h - fontH.small) / 2)
    local muted = e.rolledBack
    -- The selection band and the hover fill are bright: on such a row the secondary text, the
    -- rolled-back text and a negative amount all move to the readable token instead of staying
    -- faint or red on light. The sign, the rollback words and the strike stay exactly where they
    -- were -- nothing here ever leans on colour alone.
    local tokenText = (muted and not lit) and "textFaint" or "text"
    local tokenMuted = lit and "text" or (muted and "textFaint" or "textMuted")
    local amountToken = muted and tokenText
        or ((e.amount >= 0 and "positive") or (lit and "text" or "negative"))
    if cols.compact then
        text(self, self.timeText, cols.time, ty, tokenMuted)
        local coinX = cols.amountR - textWidth(e.valueText) - COIN_SMALL - 6
        drawCoin(self, e.currency, coinX, math.floor((h - COIN_SMALL) / 2), COIN_SMALL)
        textRight(self, e.valueText, cols.amountR, ty, amountToken)
        if muted then strike(self, cols.time, ty, cols.amountR - cols.time) end
        return
    end
    text(self, e.time, cols.time, ty, tokenMuted)
    text(self, self.kindText, cols.kind, ty, tokenText)
    text(self, self.partyText, cols.party, ty, tokenText)
    text(self, self.descText, cols.desc, ty, tokenMuted)
    if self.feeX then text(self, e.feeNote, cols.desc + self.feeX, ty, lit and "textMuted" or "textFaint") end
    textRight(self, e.amountText, cols.amountR, ty, amountToken)
    textRight(self, amountText(e.after), cols.balanceR, ty, tokenText)
    if muted then
        text(self, getText(T .. "Wallet_RolledBack"), cols.status, ty, lit and "text" or "textFaint")
        strike(self, cols.time, ty, cols.balanceR - cols.time)
    elseif cols.status then
        text(self, "-", cols.status, ty, lit and "textMuted" or "textFaint")
    end
end


-- Market row: icon + name over the item-state line, the seller, the price, what is
-- left of the listing window, and the row's own action button (buy / cancel / bid / pull back).
-- The row body only selects and reads: ECRowActions owns those buttons, so there is no
-- hit-tested area of a row that spends money any more. `list.actionDisabled` closes every
-- button at once (frozen, no terminal in reach, a write in flight); a row that offers nothing
-- (an own listing on the browse page, an auction that ended) paints its state as plain text.
-- The auction tables share the cell: their `cols` drops the qty/seller columns (both live in
-- the name block) and adds the bid-count one, so every column here is painted only when the
-- owning table asked for it. An auction's record is a button on its card, not on the row.
local ListingCell = ISPanel:derive("MinidoracatEconomyListingCell")

function ListingCell:render()
    local e = self.entry
    if not e then return end
    local cols = self.list.cols
    local h = self.height
    local lit = rowBackground(self)
    drawIcon(self, e.texture, cols.icon, math.floor((h - ITEM_ICON) / 2), ITEM_ICON)
    local half = math.floor(h / 2)
    local nameText = fitText(e.nameText, cols.nameW)
    text(self, nameText, cols.name, half - fontH.small - 2, "text")
    if e.altName then
        local altX = cols.name + textWidth(nameText) + 8
        local altW = cols.name + cols.nameW - altX
        if altW > 20 then text(self, fitText(e.altName, altW), altX, half - fontH.small - 2, litToken(lit, "textFaint")) end
    end
    if e.statusText then text(self, fitText(e.statusText, cols.nameW), cols.name, half + 2, litToken(lit, "textFaint")) end
    local ty = math.floor((h - fontH.small) / 2)
    local rightOfName = cols.name + cols.nameW
    -- Every value paints inside the column it belongs to (cols.<key>W is that slot): a strip
    -- that ran out of room -- a big font in a narrow window -- truncates here instead of
    -- letting two columns overlap, and the row's record window still spells it out in full.
    if cols.qtyR then
        textRight(self, fitText(tostring(e.qty), cols.qtyW), cols.qtyR, ty,
            e.qty > 1 and "accent" or litToken(lit, "textFaint"))
    end
    if cols.sellerX then
        text(self, fitText(e.seller, cols.sellerW), cols.sellerX, ty, litToken(lit, "textMuted"))
        rightOfName = cols.sellerX + cols.sellerW
    end
    local priceText = fitText(e.priceText, cols.priceW)
    textRight(self, priceText, cols.priceR, ty, "accent")
    local coinX = cols.priceR - textWidth(priceText) - COIN_SMALL - 4
    if e.currency == nil then
        -- a record that carries no currency says "unknown" where the coin goes, instead of being
        -- read as the default one (the coin names every other row's currency)
        local curR = cols.priceR - textWidth(priceText) - 4
        if curR - textWidth(e.currencyText) > rightOfName then textRight(self, e.currencyText, curR, ty, "warn") end
    elseif coinX > rightOfName then
        drawCoin(self, e.currency, coinX, math.floor((h - COIN_SMALL) / 2), COIN_SMALL)
    end
    if cols.bidsR then
        textRight(self, fitText(e.bidsText, cols.bidsW), cols.bidsR, ty, litToken(lit, e.bidsToken or "textFaint"))
    end
    textRight(self, fitText(e.expiresText, cols.expiresW), cols.expiresR, ty, litToken(lit, e.expiresToken or "textFaint"))
    local chipY = math.floor((h - CHIP_H) / 2)
    R.begin(self)
    if e.actionId ~= nil then
        -- withdrawing a listing or an auction looks the same here as on its detail card
        local danger = e.actionId == "cancel" or e.actionId == "acancel"
        R.put(self, e.actionId, e.actionLabel, cols.actionX, chipY, cols.actionW, CHIP_H,
            self.list.actionDisabled ~= true and e.actionOff ~= true, danger and "danger" or nil)
    else
        textCentre(self, e.actionLabel, cols.actionX + cols.actionW / 2, ty, litToken(lit, e.actionToken or "textFaint"))
    end
    R.finish(self)
end

-- Picker strip (list dialog): the picker is a grid, but VirtualList is a one-column list, so one
-- list row carries a whole strip of tiles (entry = the array of candidates on this line) and
-- paints them itself. Hit testing reads the same cols.tileW, so the click and the paint can never
-- disagree; hover comes from the list (cols.tileW + list.hoverIndex/hoverCol, resolved once per
-- frame by the dialog) instead of the cell's own mouse, which only knows the whole strip.
local function gridCandidate(list)
    local row = list:getSelectedIndex()
    local strip = row and list.items[row]
    return strip and strip[math.min(list.ecColumn or 1, #strip)] or nil
end

-- The strips of a tile grid (VirtualList keeps one strip of up to `perRow` entries per list row):
-- the listing dialog's backpack picker and the item pages' grids (ECPanelGrid) cut them alike.
-- `keep(e)` drops entries when given. Answers the strips and how many entries they hold.
function W.gridStrips(rows, perRow, keep)
    local grid, strip, shown = {}, nil, 0
    perRow = math.max(1, perRow or 1)
    for i = 1, #rows do
        local e = rows[i]
        if keep == nil or keep(e) then
            if strip == nil or #strip >= perRow then
                strip = {}
                grid[#grid + 1] = strip
            end
            strip[#strip + 1] = e
            shown = shown + 1
        end
    end
    return grid, shown
end

-- The entry under (x, y) of a strip grid, with its strip index and its column; nil outside the
-- tiles (a row gap, the empty tail of a strip, the scrollbar column). The paint reads the same
-- cols.tileW, so a click and the tile drawn under it can never disagree.
function W.tileAt(list, x, y)
    local tw = list.cols.tileW
    if not tw or x < 0 or x >= list:cellWidth() then return nil end
    local index = list:indexAt(x, y)
    if not index then return nil end
    local tiles = list:getItems()[index]
    local col = math.floor(x / tw) + 1
    local e = tiles and tiles[col]
    if not e then return nil end
    return e, index, col
end

-- A strip grid's keys (its cursor is the picked strip plus list.ecColumn): the arrows walk the
-- tiles and wrap at a strip's ends, PgUp / PgDn move a page, Home / End go to the first and the
-- last tile, Enter / Space (controller A) answer the tile to open. Answers whether the key was
-- taken and, for Enter / Space, that entry. An arrow that cannot move is left to the engine: the
-- keyboard still eats it, while the D-pad steps out of the grid at its edge instead of being
-- trapped in it.
function W.gridFocusKey(list, key)
    local rows, k = list.items, Keyboard
    if #rows == 0 then return false end
    if key == k.KEY_RETURN or key == k.KEY_NUMPADENTER or key == k.KEY_SPACE then
        return true, gridCandidate(list)
    end
    local was, wasCol = list:getSelectedIndex(), list.ecColumn
    local row = math.max(1, math.min(#rows, was or 1))
    local col = math.max(1, math.min(list.ecColumn or 1, #rows[row]))
    local page = math.max(1, math.floor(list.height / (list.rowHeight + (list.padding or 0))))
    if key == k.KEY_LEFT then
        if col > 1 then col = col - 1
        elseif row > 1 then row = row - 1; col = #rows[row] end
    elseif key == k.KEY_RIGHT then
        if col < #rows[row] then col = col + 1
        elseif row < #rows then row = row + 1; col = 1 end
    elseif key == k.KEY_UP then row = math.max(1, row - 1)
    elseif key == k.KEY_DOWN then row = math.min(#rows, row + 1)
    elseif key == k.KEY_PRIOR then row = math.max(1, row - page)
    elseif key == k.KEY_NEXT then row = math.min(#rows, row + page)
    elseif key == k.KEY_HOME then row, col = 1, 1
    elseif key == k.KEY_END then row = #rows; col = #rows[row]
    else return false end
    list.ecColumn = math.min(col, #rows[row])
    list:setSelectedIndex(row)
    list:scrollToIndex(row)
    return row ~= was or list.ecColumn ~= wasCol
end

local CandidateCell = ISPanel:derive("MinidoracatEconomyCandidateCell")

function CandidateCell:render()
    local tiles = self.entry
    if not tiles then return end
    local Skin = U.Skin
    local cols = self.list.cols
    local tw, th = cols.tileW, cols.tileH
    local hoverCol = self.list.hoverIndex == self.index and self.list.hoverCol or nil
    for i = 1, #tiles do
        local e = tiles[i]
        local x = (i - 1) * tw
        local alpha = e.ok and 1 or 0.4
        local iconX = x + math.floor((tw - TILE_ICON) / 2)
        Skin.fill(self, x + 2, 2, tw - 4, th - 4, color("card"), "round", alpha)
        if Keys.isKeyboardFocused(self.list) and self.list:isSelected(self.index)
            and i == math.min(self.list.ecColumn or 1, #tiles) then
            fill(self, x + 2, 2, tw - 4, th - 4, "selected")
            Keys.drawRing(self, x + 6, 6, tw - 12, th - 12, U.theme)
        end
        if (e.ok or e.requestTag) and hoverCol == i then   -- a request tile opens its request
            Skin.fill(self, x + 2, 2, tw - 4, th - 4, color("hover"), "round", 1)
        end
        if e.texture then
            self:drawTextureScaled(e.texture, iconX, 6, TILE_ICON, TILE_ICON, alpha, 1, 1, 1)
        else
            Skin.border(self, iconX, 6, TILE_ICON, TILE_ICON, color("border"), "round", alpha)
        end
        -- the refusal dot owns the far corner; the lot count sits to its left
        local rightX = x + tw - 4
        if not e.ok then
            Skin.dot(self, x + tw - 12, 5, 7, color("negative"))
            rightX = x + tw - 14
        end
        if e.qtyText then textRight(self, e.qtyText, rightX, 4, e.ok and "accent" or "textFaint") end
        local label = fitText(e.name, tw - 8)
        local nameY = 6 + TILE_ICON + 6
        textCentre(self, label, x + tw / 2, nameY, e.ok and "text" or "textFaint")
        if e.tagText then
            textCentre(self, fitText(e.tagText, tw - 8), x + tw / 2, nameY + fontH.small + 1, e.tagToken or "warn")
        end
    end
end

-- ---------- market history ----------
-- The player's own market ring (market.history): two lines per row, so the row height follows
-- the font the way itemRowHeight does.
local function historyLine() return fontH.small + 8 end
local function historyRowHeight() return historyLine() * 2 + 8 end

local HISTORY_KINDS = { "listed", "sold", "bought", "cancelled", "expired", "delisted", "restored", "reclaimed",
    "auction_created", "auction_bid", "auction_outbid", "auction_sold", "auction_won",
    "auction_unsold", "auction_cancelled", "auction_restored",
    "wanted_created", "wanted_filled", "wanted_sold", "wanted_closed", "wanted_raised", "wanted_offer_met",
    "wanted_returned" }
local HISTORY_TOKENS = { sold = "positive", bought = "positive", delisted = "warn", expired = "warn", reclaimed = "warn",
    auction_sold = "positive", auction_won = "positive", auction_outbid = "warn",
    auction_unsold = "warn", auction_cancelled = "warn", auction_created = "textFaint",
    wanted_created = "textFaint", wanted_filled = "positive", wanted_sold = "positive", wanted_returned = "warn" }
-- A buy order's record quotes its price per unit (the raise, the asking price a raise met), not a
-- wallet movement: those amounts are spelled "each" and never signed.
local EACH_KINDS = { wanted_raised = true, wanted_offer_met = true }

-- A market/auction record kind as words (the filter chips and the rows): a kind a newer server
-- writes reads as the translated "unknown", the kind in the log.
local function marketKindText(kind)
    return getTextOrNull(T .. "Market_Kind_" .. tostring(kind)) or U.unknownText("market kind", kind)
end

-- A record's reason as words (U.marketReasonText), nil for none.
function W.historyReason(rec)
    local reason = rec.reason
    if type(reason) ~= "string" or reason == "" then return nil end
    return U.marketReasonText(reason, rec.kind)
end

-- What a buy order paid in items instead of coins ("3 x Bandage"), or nil.
function W.payItemText(rec)
    local n = tonumber(rec.payQty)
    if n == nil or type(rec.payItem) ~= "string" then return nil end
    return getText(T .. "Card_ItemQty", itemName(rec.payItem), tostring(math.floor(n)))
end

-- A market record's own amount, unsigned, as the admin desk lists it: the gross price, a buy
-- order's per-unit price (a raise, an asking price it met) spelled "each", or the items a buy
-- order was paid in. nil for a record that carries none of them -- never a made-up zero.
function W.recordAmountText(rec)
    local price = tonumber(rec.price)
    if price == nil then return W.payItemText(rec) end
    if EACH_KINDS[tostring(rec.kind)] then return getText(T .. "Wanted_Each", amountText(price)) end
    return amountText(price)
end

-- A receipt file holds one line per posting (ECExport), so a hold or a refund also writes the
-- reserved bucket's mirror: a line that leaves the spendable balance as it was. The statement,
-- its month totals and the admin's copy of it follow the receipt ring, which never holds one --
-- the spendable side of the same transaction is the line. A line without availableBefore (the
-- ring, an older file) is never a mirror.
function W.isMirrorLine(e)
    return e.availableBefore ~= nil and e.availableBefore == e.availableAfter
end

-- The other side a statement line names, or nil: the viewer's own account is no other side (a
-- hold's spendable line points at its own reserved bucket).
function W.otherParty(cp)
    if cp == nil or C.isMe(cp) then return nil end
    return cp
end

-- One history line. The amount is what the record moved for this player: a sale nets the tax
-- off, money leaving the account (a purchase, a bid the auction now holds, the price the
-- winner paid) is negative, and everything else is the price as it stood. It is always named
-- with the currency the record itself was written in; a record that moved no money at all
-- (a listing that was pulled back, an expiry) keeps a dash instead of a zero.
local function historyRow(rec, offsetMin)
    local kind = tostring(rec.kind or "")
    local qty = math.max(1, math.floor(tonumber(rec.qty) or 1))
    local price = tonumber(rec.price)
    local amount = price
    if amount ~= nil then
        if kind == "sold" or kind == "auction_sold" or kind == "wanted_sold" then amount = price - (tonumber(rec.tax) or 0)
        elseif kind == "bought" or kind == "auction_bid" or kind == "auction_won" or kind == "wanted_filled" then
            amount = -price
        end
    end
    -- a delivery paid in items moved no coins: the items are the amount, given or received
    local paid = price == nil and W.payItemText(rec) or nil
    local money = amount ~= nil and (amountText(amount) .. " " .. currencyLabel(rec.currency)) or nil
    if paid then
        money = (kind == "wanted_filled" and "-" or "+") .. paid
    elseif money and EACH_KINDS[kind] then
        money = getText(T .. "Wanted_Each", money)
    end
    -- a record about a whole buy order of several types says how many it takes (rec.kinds)
    local name = C.wantedName(rec.item, rec.kinds)
    local lot = lotText(qty)
    local parts = { stampText(tonumber(rec.ts) or 0, offsetMin) }
    if type(rec.other) == "string" and rec.other ~= "" then
        parts[#parts + 1] = getText(T .. "Market_History_Other", rec.other)
    end
    local reason = W.historyReason(rec)
    if reason then parts[#parts + 1] = reason end
    local label = marketKindText(kind)
    local detail = table.concat(parts, "  ")
    return {
        recordKey = U.recordKey(rec),
        rec = rec, item = type(rec.item) == "string" and rec.item or nil, qty = qty,   -- the detail card
        kind = kind,
        ts = tonumber(rec.ts) or 0,           -- the filter bar pages/sorts on the raw numbers
        amount = amount or 0,                 -- the sort key; the painted value is below
        currency = type(rec.currency) == "string" and rec.currency or nil,
        kindText = label,
        kindToken = HISTORY_TOKENS[kind] or "text",
        nameText = lot and (name .. " " .. lot) or name,
        amountText = money or "-",
        detailText = detail,
        rolledBack = rec.rolledBack == true,
        -- what the page's keyword box searches: the item (localised name and raw fullType), the
        -- kind, and the whole detail line -- which is where the counterparty and the reason are
        searchText = string.lower(table.concat({ name, tostring(rec.item or ""), label, detail }, " ")),
    }
end

-- ---------- auction history ----------
-- The auction ring (auction.history) is painted by the very same HistoryCell: the kinds the
-- server can write are a fixed set, so the kind column is measured from them.
local AUCTION_HISTORY_KINDS = { "auction_created", "auction_bid", "auction_sold", "auction_unsold",
    "auction_cancelled", "auction_restored" }

-- The accounts an entry names, in the order they matter: who sold it, who bid, who won, and
-- (on a bid) who was overtaken. Each has a label key of its own.
local ACCOUNT_KEYS = { { "Seller", "seller" }, { "Bidder", "bidder" }, { "Buyer", "buyer" },
    { "Previous", "previous" } }

-- One auction-history line. The amount is the auction's own price - the opening bid, one bid,
-- or what the item went for - and never a wallet delta: two bids in a row are two amounts, not
-- a charge taken twice, so nothing here is ever painted with a minus sign. An old auction.bid
-- event carries neither qty nor item; an unknown field is left out instead of invented.
local function auctionHistoryRow(rec, offsetMin)
    local kind = tostring(rec.kind or "")
    local price = tonumber(rec.price)
    local qty = tonumber(rec.qty)
    local lot = qty and lotText(math.max(1, math.floor(qty))) or nil
    local name = (type(rec.item) == "string" and rec.item ~= "") and itemName(rec.item) or "-"
    local id = tostring(rec.auctionId or rec.listingId or "-")
    -- the id sits right behind the time: the detail line is fitted to the card, and the id is
    -- the one thing on it the player may have to read out loud
    local parts = { stampText(tonumber(rec.ts) or 0, offsetMin), getText(T .. "Auction_History_Id", id) }
    for _, spec in ipairs(ACCOUNT_KEYS) do
        local who = rec[spec[2]]
        if type(who) == "string" and who ~= "" then
            parts[#parts + 1] = getText(T .. "Auction_History_" .. spec[1], who)
        end
    end
    return {
        recordKey = U.recordKey(rec),
        rec = rec, item = (type(rec.item) == "string" and rec.item ~= "") and rec.item or nil,   -- the detail card
        qty = qty and math.max(1, math.floor(qty)) or nil,
        kind = kind,
        ts = tonumber(rec.ts) or 0,           -- the filter bar pages/sorts on the raw numbers
        amount = price or 0,
        kindText = marketKindText(kind),
        kindToken = HISTORY_TOKENS[kind] or "text",
        nameText = lot and (name .. " " .. lot) or name,
        currency = type(rec.currency) == "string" and rec.currency or nil,
        amountText = price and (amountText(price) .. " " .. currencyLabel(rec.currency)) or "-",
        detailText = table.concat(parts, "  "),
        rolledBack = rec.rolledBack == true,
    }
end

local HistoryCell = ISPanel:derive("MinidoracatEconomyMarketHistoryCell")

function HistoryCell:render()
    local e = self.entry
    if not e then return end
    local cols = self.list.cols
    local w, h = self.width, self.height
    local lit = rowBackground(self)
    local line = historyLine()
    local top = math.max(0, math.floor((h - line * 2) / 2))
    local muted = e.rolledBack
    -- the statement's rule, here too: on a selected or hovered row the faint texts read in the
    -- readable token, and the rollback words and the strike stay put
    local faint = lit and "text" or "textFaint"
    local kindToken = e.kindToken == "textFaint" and faint or e.kindToken
    text(self, e.kindText, cols.kind, top, muted and faint or kindToken)
    text(self, fitText(e.nameText, cols.nameW), cols.name, top, muted and faint or "text")
    textRight(self, e.amountText, cols.amountR, top, muted and faint or "accent")
    if muted then
        text(self, getText(T .. "Wallet_RolledBack"), cols.status, top, faint)
        strike(self, cols.kind, top, cols.amountR - cols.kind)
    end
    text(self, fitText(e.detailText, w - cols.kind - PAD), cols.kind, top + line, faint)
end

-- Count bubble on the top-right corner of a tab button (the Mail tab): a red circle through the
-- framework's dot texture, widened into a pill from two digits on. The float button paints the
-- same shape without the toolkit (U.init has not run before the first window opens).
local BADGE_FILL = { r = 0.85, g = 0.2, b = 0.2, a = 1 }
local BADGE_RIM = { r = 1, g = 1, b = 1, a = 1 }
local function drawBadge(el, rightX, y, n)
    local label = n > 99 and "99+" or tostring(n)
    local size = math.max(18, fontH.small + 6)
    local w = math.max(size, textWidth(label) + 8)
    local x = rightX - w
    if w <= size then
        U.Skin.dot(el, x, y, size, BADGE_FILL, BADGE_RIM)
    else
        U.Skin.fill(el, x, y, w, size, BADGE_FILL, "pill")
        U.Skin.border(el, x, y, w, size, BADGE_RIM, "pill")
    end
    el:drawTextCentre(label, x + w / 2, y + math.floor((size - fontH.small) / 2), 1, 1, 1, 1, UIFont.Small)
end

-- "price_desc" -> "price", true. The default time sort is newest first and its ascending twin
-- is a server key of its own ("time_asc"), so no column ever resolves to an ascending "time".
-- The market and auction headers (UI.TableHeader) read the page's sort through it too.
local function sortParts(sort)
    local key = tostring(sort or "")
    local base = string.match(key, "^(.*)_desc$")
    if base then return base, true end
    return key, false
end

-- ---------- toolbar helpers ----------

-- One wrapped row of toolbar controls between x and right; returns the y under the last row.
-- Wrapping is what keeps a toolbar inside the workspace at every font scale and in every language
-- (a Japanese "Refresh" is not an English one), and `gap` is the room a caption over the next row
-- needs. Each control is centred in the band, so a tall entry and a short chip line up.
local function placeRow(items, x, y, right, band, gap)
    local cx, cy = x, y
    for i = 1, #items do
        local el = items[i]
        if cx > x and cx + el.width > right then
            cx = x
            cy = cy + band + gap
        end
        el:setX(cx)
        el:setY(cy + math.floor((band - el.height) / 2))
        cx = cx + el.width + 6
    end
    return cy + band
end

-- A list page's toolbar inside its card, from y (UI redesign 2026-12-11): the mode tabs, then
-- `tools` (the search box and its drop-downs, each under a caption capH tall; may be empty), and
-- `right` (view tabs, refresh, the primary action) at the right end. One row when it all fits,
-- the first tool taking the room left over; else two fixed rows -- the tabs with `right` on top,
-- the tools under them (wrapping only past that) -- so a long language never scatters the
-- controls. Returns the y under the bar.
function W.tradeBar(tabs, tools, right, x, y, rightX, band, capH)
    local rw, tw = 0, 0
    for i = 1, #right do rw = rw + right[i].width + 6 end
    for i = 1, #tools do tw = tw + tools[i].width + 6 end
    local spare = rightX - x - tabs.width - 12 - tw - rw
    local rowY = (spare >= 0 and #tools > 0) and y + capH or y
    tabs:setX(x); tabs:setY(rowY + math.floor((band - tabs.height) / 2))
    local ax = rightX - rw + 6
    for i = 1, #right do
        local b = right[i]
        b:setX(ax); b:setY(rowY + math.floor((band - b.height) / 2))
        ax = ax + b.width + 6
    end
    if #tools == 0 then return rowY + band end
    if spare < 0 then return placeRow(tools, x, rowY + band + 6 + capH, rightX, band, capH + 6) end
    tools[1]:setWidth(tools[1].width + spare)
    return placeRow(tools, x + tabs.width + 12, rowY, rightX - rw - 6, band, capH + 6)
end

-- Native combo box, skinned with the mod's own tokens: a category or sort set is a short list of
-- words, which is exactly what ISComboBox is for. A chip per category, wrapped into three rows at
-- a large font, was the old cost of the very same choice.
local function newCombo(owner, width, onChange)
    local c = ISComboBox:new(0, 0, width, math.max(26, fontH.small + 12), owner, onChange)
    c:initialise()
    c:instantiate()
    -- Restore the parent's stencil pixels after the native text clip (ISComboBox.lua:284-299).
    c.doRepaintStencil = true
    c.backgroundColor = color("well")
    c.borderColor = color("border")
    c.textColor = color("text")
    c.backgroundColorMouseOver = color("hover")
    owner:addChild(c)
    return c
end

-- The index whose data is `value`, so the box always shows the filter that is really in force (the
-- sortable table header sets the same value from a click).
local function comboSelect(combo, value)
    for i = 1, #combo.options do
        if combo:getOptionData(i) == value then
            combo.selected = i
            return true
        end
    end
    return false
end

-- Refill a box from a key list: the label comes from the caller, the data is the key the filter
-- itself sends, and the box lands back on the value in force. An open popup goes with the old
-- options — it is added to the UIManager, so it would outlive them.
local function comboFill(combo, keys, label, selected)
    if combo.expanded == true then
        combo.expanded = false
        if combo.popup and combo.popup.parentCombo == combo then combo:hidePopup() end
    end
    combo:clear()
    for i = 1, #keys do combo:addOptionWithData(label(keys[i]), keys[i]) end
    comboSelect(combo, selected)
end

-- ISComboBox paints its selected option unfitted, so the box is measured from its own widest
-- option instead of a constant: a translated category never runs past the border.
local function comboWidth(combo, minW, maxW)
    local wanted = minW
    for i = 1, #combo.options do
        wanted = math.max(wanted, textWidth(combo:getOptionText(i)) + 30)
    end
    return math.max(minW, math.min(maxW, wanted))
end

-- The native popup is shared with other combo boxes (ISComboBox.lua:185-215); only close it when
-- this box owns it. Used by the admin filter rows' own combos (actor, account class).
local function closeCombo(combo)
    if not combo or not combo.expanded then return end
    combo.expanded = false
    if combo.popup and combo.popup.parentCombo == combo then combo:hidePopup() end
end

-- Browse sort options. Every key here is one the server accepts (ECMarket.SORTS / ECAuction.SORTS)
-- *and* one the sortable header can produce, so the box and the header arrow can never disagree.
-- A key the server does not know is answered with the *default* page, and the page then sees an
-- answer for a sort it did not ask for and asks again — an endless resend. So this list is the one
-- place either page names a sort. A spec without a title key keeps the string it already had.
local MARKET_SORTS = {
    { "time" }, { "time_asc" }, { "price" }, { "price_desc" },
    { "name", "Market_Col_Item" }, { "name_desc", "Market_Col_Item" },
    { "qty", "Market_Col_Qty" }, { "qty_desc", "Market_Col_Qty" },
    { "seller", "Market_Col_Seller" }, { "seller_desc", "Market_Col_Seller" },
    { "expires", "Market_Col_Expires" }, { "expires_desc", "Market_Col_Expires" },
}
local AUCTION_SORTS = {
    { "ending", "Auction_Col_Ends" }, { "ending_desc", "Auction_Col_Ends" },
    { "price", "Auction_Col_Bid" }, { "price_desc", "Auction_Col_Bid" },
    { "bids", "Auction_Col_Bids" }, { "bids_desc", "Auction_Col_Bids" },
    { "name", "Market_Col_Item" }, { "name_desc", "Market_Col_Item" },
}

-- Comparing prices across currencies is not a comparison at all, so the server refuses a price
-- sort while the browse filter is "every currency" (error currency_required). The box simply
-- does not offer those keys there: a control that cannot be honoured must not be pressable.
local PRICE_SORTS = { price = true, price_desc = true }

local function isPriceSort(key) return PRICE_SORTS[tostring(key)] == true end

local function sortKeysFor(specs, allowPrice)
    local keys = {}
    for i = 1, #specs do
        local key = specs[i][1]
        if allowPrice or not isPriceSort(key) then keys[#keys + 1] = key end
    end
    return keys
end


-- A sort option's label: its own string when it has one, else the column's own title plus the
-- direction, so a new sortable column costs no new translation key.
local function sortLabel(specs)
    local titleOf = {}
    for i = 1, #specs do titleOf[specs[i][1]] = specs[i][2] end
    return function(key)
        local titleKey = titleOf[key]
        if titleKey == nil then return getText(T .. "Market_Sort_" .. key) end
        local _, desc = sortParts(key)
        return getText(T .. (desc and "Sort_Desc" or "Sort_Asc"), getText(T .. titleKey))
    end
end

W.ITEM_ICON = ITEM_ICON
W.currencyIds = currencyIds
W.defaultCurrency = defaultCurrency
W.currencyLabel = currencyLabel
W.moneyText = moneyText
W.currencySample = currencySample
W.quoteOf = quoteOf
W.zoneText = zoneText
W.buybackOpen = buybackOpen
W.buybackInfo = buybackInfo
W.isPriceSort = isPriceSort
W.sortKeysFor = sortKeysFor
W.itemRowHeight = itemRowHeight
W.tileSize = tileSize
W.newEntry = newEntry
W.detailLine = detailLine
W.shopLimitLines = shopLimitLines
W.readerHeight = readerHeight
W.setSummary = setSummary
W.summaryMoved = summaryMoved
W.placeField = placeField
W.itemBaseName = itemBaseName
W.drawIcon = drawIcon
W.shopError = shopError
W.sellRefusalText = sellRefusalText
W.sellRefusedLines = sellRefusedLines
W.marketError = marketError
W.stateTokens = stateTokens
W.titledName = titledName
W.stateMeters = stateMeters
W.historyError = historyError
W.readError = readError
W.capacityLines = capacityLines
W.stateLines = stateLines
W.viewLines = viewLines
W.ceilPercent = ceilPercent
W.listingFee = listingFee
W.listingRow = listingRow
W.auctionRow = auctionRow
W.candidateRow = candidateRow
W.shopRow = shopRow
W.ShopCell = ShopCell
W.MailCell = MailCell
W.StatementCell = StatementCell
W.ListingCell = ListingCell
W.gridCandidate = gridCandidate
W.litToken = litToken
W.CandidateCell = CandidateCell
W.historyRowHeight = historyRowHeight
W.HISTORY_KINDS = HISTORY_KINDS
W.AUCTION_HISTORY_KINDS = AUCTION_HISTORY_KINDS
W.marketKindText = marketKindText
W.historyRow = historyRow
W.auctionHistoryRow = auctionHistoryRow
W.HistoryCell = HistoryCell
W.drawBadge = drawBadge
W.sortParts = sortParts
W.placeRow = placeRow
W.newCombo = newCombo
W.comboSelect = comboSelect
W.comboFill = comboFill
W.comboWidth = comboWidth
W.closeCombo = closeCombo
W.sortLabel = sortLabel
W.MARKET_SORTS = MARKET_SORTS
W.AUCTION_SORTS = AUCTION_SORTS

W.remainText = U.remainText

-- A small chip that shows a framework icon instead of its label (the refresh action of the trade
-- pages). The label stays the button's fullTitle, so the tooltip and the keyboard read it; without
-- the icon the label is painted as an ordinary chip.
function W.iconChipRender(b)
    U.Button.render(b)
    local hot = b.enable and b:isMouseOver()
    U.framework.Icons.draw(b, b.iconName, math.floor((b.width - 16) / 2), math.floor((b.height - 16) / 2),
        16, color(not b.enable and "textDisabled" or (hot and "text" or "textMuted")), 1)
end

function W.iconChip(owner, iconName, label, onClick)
    local Icons = U.framework and U.framework.Icons
    local hasIcon = Icons ~= nil and Icons.get ~= nil and Icons.get(iconName) ~= nil
    local b = U.Button.create(0, 0, hasIcon and CHIP_H + 10 or textWidth(label) + 22, CHIP_H,
        hasIcon and "" or label, owner, onClick, "chip")
    b.fullTitle = label
    if hasIcon then
        b.iconName = iconName
        b.render = W.iconChipRender
    end
    owner:addChild(b)
    return b
end

-- Enter (or controller A) on a mode tab row: the next tab, and from the last one back to the
-- first (`tabs.firstId`, set by the owner). The arrows are the tab row's own (UI.Tabs:onFocusKey).
function W.tabsNext(tabs)
    if not tabs:selectRelative(1) then tabs:setSelected(tabs.firstId) end
end

-- The record pane beside a list (ECDetailWindow D.place): the list at x, w wide, gives the pane its
-- right-hand part from top to bottom and keeps the rest, which is returned. g.paneW == 0 (no pane
-- in this window, or too small for one) keeps the list whole, and the page's record floats.
function W.dockList(g, x, w, top, bottom)
    local pw = g.paneW or 0
    if pw <= 0 then return w end
    g.paneX, g.paneY, g.paneH, g.paneOn = x + w - pw, top, bottom - top, true
    return w - pw - PAD
end

-- The mode row of a trade page: the framework's segmented tabs (accent underline on the open one),
-- `items` as UI.Tabs takes them, `onSelect(owner, id)` on a change.
function W.modeTabs(owner, items, selected, onSelect)
    local tabs = U.framework.Tabs.new({ height = math.max(CHIP_H, fontH.small + 10), theme = U.theme,
        target = owner, selected = selected, items = items, onSelect = onSelect })
    tabs.firstId = items[1].id
    tabs.forceClick = W.tabsNext
    owner:addChild(tabs)
    return tabs
end

-- The shop row that buys `fullType` back right now - the sku's own switch, the server-wide one,
-- the currency's cap block and coin room for at least one lot, and SKU share room all open -
-- trying currency `first` before the others: the row and its currency, or nil. Read from the
-- catalog the client holds (the page and the item menu share it); the server quotes again when
-- the sale goes out.
local function currencyOrder(first)
    local order = {}
    if first ~= nil then order[1] = first end
    for _, id in ipairs(currencyIds()) do
        if id ~= first then order[#order + 1] = id end
    end
    return order
end

function W.buybackRow(shop, fullType, first)
    if type(shop) ~= "table" then return nil end
    -- A different currency or SKU may still be open. Keep the first refusal for the
    -- menu only if none can buy; no refusal means the shop never buys this item.
    local refusal
    for _, cur in ipairs(currencyOrder(first)) do
        for _, it in ipairs(shop.items or {}) do
            if it.item == fullType then
                local row = shopRow(it, cur, shop.buyback, shop)
                if row.buybackCanSell then return row, cur end
                if row.buyback and not refusal then refusal = row.buybackStatusWithZone end
            end
        end
    end
    return nil, nil, refusal
end

return W
