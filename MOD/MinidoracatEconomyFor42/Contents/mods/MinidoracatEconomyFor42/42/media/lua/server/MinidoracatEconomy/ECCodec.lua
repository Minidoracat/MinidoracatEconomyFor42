-- MinidoracatEconomyFor42 - listing whitelist + bounded item snapshots (server; spec 12 stage D,
-- 17.1, stage A7).
--
-- The market never stores an InventoryItem (Lua has no ByteBuffer for save/load): a listing keeps a
-- bounded snapshot and the buyer gets a rebuilt item. Only item classes whose rebuild is faithful
-- may be listed, and the host decides which in MinidoracatEconomy/whitelist.json
-- (display categories -- EC.itemCategory, the class's own when a MOD script sets none -- extra
-- fullTypes, excluded fullTypes). The file is the single source of
-- truth, like the shop's catalog.json: the admin page edits it through Codec.update (one category
-- or one item per write) and Codec.updateCategories (a batch of categories), the listing requests
-- through Codec.allowTypes (the item types a decision opens) - each written straight back and
-- refused with whitelist_stale when the file on disk changed since the last load - and a hand
-- edit takes effect on reload or by itself within about
-- half a minute (S.watchFile). Fixed rules on top of
-- the file: none of EC.LISTING_FIXED_TYPES (live animals; radios travel with their DeviceData,
-- clothing with its per-part holes / blood / dirt / patches and its look, a watch or alarm clock
-- with its alarm, a key with its id and a padlock with its key count, furniture with its sprite
-- and light, a map with its map id), nothing rotten, equipped (worn clothing and bags included) or
-- favourite or broken, no bag or key ring with anything in it, and no modData
-- larger than the snapshot may carry (the data itself travels: vanilla writes customName /
-- condition:* there). State a snapshot cannot carry is refused instead of dropped: a notebook's
-- writing or author lock, applied poison, a prepared dish's ingredients, a fertilized egg, a
-- patch sewn over a hole, a disc or tape left inside a device, a stash map. The one exception
-- is the markers a player drew on a map (owner decision 2026-10-14): Lua cannot read them, the
-- buyer gets a clean map, and the client warns the player before the map leaves (EC.isMapType).
--
-- Engine references (snapshot 42.20.4-20260826, all exercised in A7):
--   instanceItem                    LuaManager.java:5610-5620
--   getCondition/setCondition       InventoryItem.java:2818-2820
--   getCurrentUses/setCurrentUses   InventoryItem.java:2577-2579 ; DrainableComboItem.java:72-75
--   getAge/setAge                   InventoryItem.java:2629-2631
--   getHaveBeenRepaired/set         InventoryItem.java:3147-3149
--   getModData                      InventoryItem.java:433-437
--   Literature read pages           Literature.java:456
--   FluidContainer Empty/addFluid/getAmount/getPrimaryFluid  FluidContainer.java:867, 921, 558, 792 ; Fluid.Get Fluid.java:99
--     canPlayerEmpty/setCanPlayerEmpty/isInputLocked/setInputLocked  FluidContainer.java:200-212
--   HandWeapon getAllWeaponParts/detachWeaponPart  HandWeapon.java:1690-1692, 1807-1809
--   getCategory (main type) / getDisplayCategory   InventoryItem.java:681-683, 3135-3137
--   script daysTotallyRotten (1e9 = never rots)    Item.java:90-91, 594-596
--   head condition / head repairs / sharpness       InventoryItem.java:3167-3183, 4589-4641, 4789-4823
--   rounds, magazine, chamber, jam, fire mode       InventoryItem.java:3917-3923 ; HandWeapon.java:2064-2141, 2252-2258
--   infected / key id / remote pairing              InventoryItem.java:3759-3765, 1739-1748
--   raw food values (the *Unmodified getters)       Food.java:1767-1785, 1912-2144
--   writing / author lock                           Literature.java:43-44, 502-521
--   worn = equipped                                 InventoryItem.java:3426-3434 ; IsoGameCharacter.java:10355-10362
--   clothing levels / patches                       Clothing.java:741-787, 936-942, 944-981, 995-997, 1065-1072, 1132-1134
--   per-part holes / blood / dirt / patch visuals   ItemVisual.java:502-606 ; BloodBodyPartType.java:10-47
--   look (random on first getVisual)                InventoryItem.java:2320-2336 ; ItemVisual.java:127-222, 727-741
--   custom colour                                   InventoryItem.java:636-646, 3102-3104, 3645-3651
--   raw custom name (getName adds prefixes)         InventoryItem.java:2428-2479, 3204-3206
--   preview maxima                                  InventoryItem.java:2502, 2705-2715, 3909-3911 ; FluidContainer.java:530
--   device battery / medium                         DeviceData.java:84, 259-273, 588-601, 1310-1330 ; KahluaConverterManager.java:206
--   device build readings / saved channels (42.22.2) RecipeCodeOnCreate.java:569-589 ; Item.java:1780-1800 ;
--                                                   DeviceData.java:122-184, 597-599, 1249-1284 ;
--                                                   DevicePresets.java:14, 119-142 ; PresetEntry.java:18-21
--   wristwatch alarm (hour, minute, set)            AlarmClockClothing.java:71-79, 232-254, 262-310
--                                                   (42.21.0; the server sets it the same way,
--                                                   SyncPlayerAlarmClockPacket.java:45-58)
--   map id / stash map (42.21.0)                    MapItem.java:134-140, 147-159 ; Item.java:1387-1389, 1806-1812 ;
--                                                   InventoryItem.java:1774-1777, 3656-3672 ; StashSystem.java:148-191

if not MinidoracatEconomy or not MinidoracatEconomy.Shop then
    require "MinidoracatEconomy/ECShop"
end
local EC = MinidoracatEconomy
local S = EC and EC.Server
local X = EC and EC.Export
if not S or not S.AUTHORITY or not X then
    return
end

EC.Codec = EC.Codec or {}
local Codec = EC.Codec

Codec.FILE = X.ROOT .. "/whitelist.json"
Codec.FILE_ACTOR = "whitelist.json"   -- who the audit names when the server took a hand edit in by itself
Codec.MODDATA_MAX_LEAVES = 32      -- scalar values a snapshot's modData may carry
Codec.MODDATA_MAX_DEPTH = 3        -- nesting: modData -> table -> table
Codec.MODDATA_STRING_MAX = 128
-- InventoryItem.setName keeps at most 256 characters (InventoryItem.java:2484-2490): a label of
-- that length is still one a MOD could give, so it travels whole instead of being dropped
Codec.LABEL_MAX = 256
-- spices, and ingredients added to a dish, a food may carry each (the journal packs a whole
-- snapshot in 128 values; vanilla recipes take at most 6 ingredients, MaxItems in evolvedrecipes.txt)
Codec.SPICES_MAX = 16
-- recipes a copy teaches of its own (a schematic rolls up to 5, ItemCodeOnCreate.java:388-405)
Codec.RECIPES_MAX = 16
-- the channels a device has saved (DevicePresets keeps 10, DevicePresets.java:14, 130-142)
Codec.PRESETS_MAX = 16
-- parts that travel inside a weapon's snapshot (carriedParts; a skateboard fits 3)
Codec.PARTS_MAX = 16
Codec.PART_LINK = "MinidoracatEconomyPart"
Codec.FILE_LINES_MAX = 5000
Codec.FIELDS = { "categories", "types", "excludeTypes" }
Codec.DEFAULT = {
    categories = {
        "Tool", "ToolWeapon", "Weapon", "WeaponCrafted", "MaterialWeapon", "Material", "Ammo",
        "FirstAid", "Bandage", "Literature", "SkillBook", "Food", "VehicleMaintenance", "Water",
        "WaterContainer", "LightSource", "Camping", "Electronics", "Household", "Cooking", "Gardening",
        "RecipeResource",
    },
    types = {},
    excludeTypes = {},
}

-- Sets answer Codec.check; the lists keep the file's order so a write-back stays diff-friendly.
local wl = { categories = {}, types = {}, excludeTypes = {}, lists = {}, loadedAt = 0, error = nil, counts = {}, hash = "0" }

-- ---------- file ----------

local function readLines()
    if not EC.Storage.clear(Codec.FILE) or EC.Storage.exists(Codec.FILE) ~= true then return nil end
    return EC.Storage.read(Codec.FILE, Codec.FILE_LINES_MAX)
end
local function readFile()
    local lines = readLines()
    return lines and table.concat(lines, "\n") or nil
end

-- Canonical serialisation: one array per line so a host can still hand-edit the file.
local function docLines(lists)
    local lines = { "{" }
    for i, field in ipairs(Codec.FIELDS) do
        local list = lists[field] or {}
        lines[#lines + 1] = '  "' .. field .. '": ' .. (#list > 0 and EC.jsonEncode(list) or "[]") .. (i < #Codec.FIELDS and "," or "")
    end
    lines[#lines + 1] = "}"
    return lines
end
-- What the file looks like while the host has never changed it (ECStorageJoin).
function Codec.defaultLines() return docLines(Codec.DEFAULT) end

local function writeDoc(lists)
    return EC.Storage.commit(Codec.FILE, docLines(lists), Codec.FILE_LINES_MAX)
end

local function hashOf(text)
    return EC.hashHex(EC.hashUpdate(EC.hashInit(), text))
end
-- The hash the file will load with once `lines` are written: Storage.commit verifies every line
-- and readFile joins them with "\n", so this is exact.
local function linesHash(lines)
    return hashOf(table.concat(lines, "\n"))
end

-- An admin edit waits while the listing requests hold a whitelist write half applied (their intent
-- names the hash the whitelist is about to have); their own Codec.allowTypes is the write they
-- wait for. Only that intent (R.writing), not any trouble of the requests file: a request store
-- that cannot be read must not lock the whitelist. Looked up at call time: ECListingRequests
-- loads after this file.
local function requestsBusy()
    local Rq = EC.ListingRequests
    return Rq ~= nil and type(Rq.writing) == "function" and Rq.writing() == true
end

local function validCategory(cat)
    return type(cat) == "string" and cat ~= "" and #cat <= 64 and not string.find(cat, "[%c%s]")
end

-- Array of short strings -> set + de-duplicated ordered list; nil, failure when malformed. A
-- failure is a code plus the facts the panel words it from (ECWidgets U.fileErrorText): the
-- server never sends a sentence.
local function stringSet(list, field)
    if list == nil then return {}, {} end
    if type(list) ~= "table" then return nil, { code = "not_array", field = field } end
    local set, ordered = {}, {}
    for i, v in ipairs(list) do
        if type(v) ~= "string" or v == "" or #v > 128 or string.find(v, "%c") then
            return nil, { code = "bad_entry", field = field, entry = i, max = 128 }
        end
        if not set[v] then
            set[v] = true
            ordered[#ordered + 1] = v
        end
    end
    return set, ordered
end

-- The decoder says "<what> at <pos> near '...'": the line is what a host can go and look at.
local function jsonFailure(text, err)
    local at = string.match(tostring(err), " at (%d+) near ")
    local pos = at and tonumber(at)
    if not pos then return { code = "json" } end
    local _, breaks = string.gsub(string.sub(text, 1, pos - 1), "\n", "")
    return { code = "json", line = breaks + 1 }
end

local function reject(failure, why)
    wl.error = failure
    EC.log("whitelist.json rejected: " .. tostring(why or EC.jsonEncode(failure)))
    return false, failure
end

-- Returns ok, failure ({ code, ... } - see stringSet; also json and unavailable).
local function loadText(text)
    wl.seen = text
    local doc, err = EC.jsonDecode(text)
    if doc == nil or type(doc) ~= "table" then
        return reject(jsonFailure(text, err), "json: " .. tostring(err or "not an object"))
    end
    local parsed, lists, counts = {}, {}, {}
    for _, field in ipairs(Codec.FIELDS) do
        -- the decoder reads {} and [] alike: an object where the list belongs would be an empty list
        if doc[field] ~= nil and not string.find(text, '"' .. field .. '"%s*:%s*%[') then
            return reject({ code = "not_array", field = field })
        end
        local set, ordered = stringSet(doc[field], field)
        if set == nil then return reject(ordered) end
        parsed[field], lists[field], counts[field] = set, ordered, #ordered
    end
    wl.categories, wl.types, wl.excludeTypes = parsed.categories, parsed.types, parsed.excludeTypes
    wl.lists = lists
    wl.counts = counts
    wl.loadedAt = EC.now()
    wl.loaded = true
    wl.error = nil
    wl.hash = hashOf(text)
    return true
end

-- Only a missing file is written as the default: one that exists but cannot be opened is kept.
function Codec.load()
    local text = readFile()
    if text == nil then
        if EC.Storage.exists(Codec.FILE) ~= false then return reject({ code = "unavailable" }) end
        if not writeDoc(Codec.DEFAULT) then return reject({ code = "unavailable" }) end
        text = readFile() or ""
    end
    return loadText(text)
end

-- withLists adds the four arrays (the admin page edits from them); admin.system only wants counts.
-- A refused file is errorCode + errorDetail, the same pair the catalog's file status carries.
function Codec.status(...)
    local withLists = ...
    local s = { loadedAt = wl.loadedAt, counts = wl.counts, path = Codec.FILE,
        errorCode = wl.error and "whitelist_invalid" or nil, errorDetail = wl.error }
    if withLists then
        for _, field in ipairs(Codec.FIELDS) do
            local copy = {}
            for i, v in ipairs(wl.lists[field] or {}) do copy[i] = v end
            s[field] = copy
        end
    end
    return s
end

local function itemExists(fullType)
    if type(fullType) ~= "string" or fullType == "" or #fullType > 128 then return false end
    local ok, found = pcall(function() return ScriptManager.instance:FindItem(fullType) ~= nil end)
    return ok and found == true
end

local function without(list, value)
    local out = {}
    for _, v in ipairs(list) do
        if v ~= value then out[#out + 1] = v end
    end
    return out
end

-- One edit from the admin page, written straight back into the file:
--   { category = "Tool", allowed = true|false }               toggle a display category
--   { fullType = "Base.Axe", mode = "allow"|"exclude"|"inherit" }  per-item override (exclude wins
--                                                             over allow in Codec.check; inherit
--                                                             clears both)
-- Returns ok, err. Refused with whitelist_stale when the file on disk no longer matches what was
-- loaded (a hand edit the page would otherwise overwrite): the server takes it in by itself
-- (S.watchFile); reload does it at once. whitelist_busy while a listing-request decision is being
-- applied (requestsBusy).
function Codec.update(args, actor)
    if type(args) ~= "table" then return false, "invalid_args" end
    local target, field, before, after
    local lists = { categories = wl.lists.categories, types = wl.lists.types, excludeTypes = wl.lists.excludeTypes, modDataKeys = wl.lists.modDataKeys }
    if args.category ~= nil then
        local cat = args.category
        if not validCategory(cat) or type(args.allowed) ~= "boolean" then return false, "invalid_args" end
        target, field = cat, "category"
        before = wl.categories[cat] == true
        after = args.allowed
        if before == after then return true end
        lists.categories = without(lists.categories, cat)
        if after then lists.categories[#lists.categories + 1] = cat end
    elseif args.fullType ~= nil then
        local ft, mode = args.fullType, args.mode
        if type(ft) ~= "string" or ft == "" or #ft > 128 or string.find(ft, "%c") then return false, "invalid_args" end
        if mode ~= "allow" and mode ~= "exclude" and mode ~= "inherit" then return false, "invalid_args" end
        -- Removing a stored rule must still work after its providing mod was uninstalled.
        if mode ~= "inherit" and not itemExists(ft) then return false, "unknown_item" end
        target, field = ft, "type"
        before = wl.excludeTypes[ft] and "exclude" or (wl.types[ft] and "allow" or "inherit")
        after = mode
        if before == after then return true end
        lists.types = without(lists.types, ft)
        lists.excludeTypes = without(lists.excludeTypes, ft)
        if mode == "allow" then lists.types[#lists.types + 1] = ft
        elseif mode == "exclude" then lists.excludeTypes[#lists.excludeTypes + 1] = ft end
    else
        return false, "invalid_args"
    end
    if requestsBusy() then return false, "whitelist_busy" end
    local onDisk = readFile()
    if onDisk == nil or hashOf(onDisk) ~= wl.hash then return false, "whitelist_stale" end
    if not writeDoc(lists) then return false, "file_write_failed" end
    local ok, err = Codec.load()   -- re-read what was written: hash, counts and a sanity parse
    if not ok then
        EC.log("whitelist.json unreadable after the panel wrote it: " .. EC.jsonEncode(err))
        return false, "file_write_failed"
    end
    X.emit("admin.whitelist", { target = target, field = field, before = before, after = after, actor = actor })
    X.audit({ action = "whitelist", target = target, field = field, before = tostring(before), after = tostring(after), admin = actor })
    return true
end

-- The rules in force as one string (the hash of the loaded file), or nil while the file is refused
-- or the one on disk is not the one loaded (a hand edit not taken in yet, an unreadable file): a
-- decision made against nil is refused. Reads the file each call: once per reply, never per item.
function Codec.ruleRev()
    local rev = Codec.currentRuleRev()
    if rev == nil then return nil end
    local onDisk = readFile()
    if onDisk == nil or hashOf(onDisk) ~= rev then return nil end
    return rev
end

-- The revision of the rules loaded now, without reading the file (nil before the first load or
-- while the file is refused): for a cached answer; a decision checks Codec.ruleRev.
function Codec.currentRuleRev()
    if wl.error ~= nil or not wl.loaded then return nil end
    return wl.hash
end

-- Is this type allowed by its own entry in the loaded file (types, and not excluded)?
function Codec.explicitlyAllowed(fullType)
    return type(fullType) == "string" and wl.types[fullType] == true and wl.excludeTypes[fullType] ~= true
end

local function sameLines(a, b)
    if a == nil or #a ~= #b then return false end
    for i = 1, #b do if a[i] ~= b[i] then return false end end
    return true
end

-- Writes `lines` (docLines) over exactly `before` (the file as checked: Storage.commit refuses
-- when the disk holds anything else) and loads them back. true, or false and `uncertain`: false
-- when the file is seen to be still `before` (nothing changed), true when that cannot be shown
-- (the write may have landed, or the file is unreadable or pending).
local function commitLines(lines, before)
    if EC.Storage.commit(Codec.FILE, lines, Codec.FILE_LINES_MAX, false, before) then
        local ok, err = Codec.load()
        if ok and wl.hash == linesHash(lines) then return true end
        EC.log("whitelist.json not as written after the server wrote it: " .. EC.jsonEncode(err or { hash = wl.hash }))
        return false, true
    end
    return false, not sameLines(readLines(), before)
end

-- The file on disk as lines when it is the one loaded (the rules a decision was made against), or
-- nil.
local function loadedLines()
    if Codec.currentRuleRev() == nil then return nil end
    local lines = readLines()
    if lines == nil or linesHash(lines) ~= wl.hash then return nil end
    return lines
end

-- The audit says what happened as facts: ok and the file hashes before and after, and for a
-- refusal the same errorCode/errorDetail pair the status carries, so the panel words both the
-- same way.
local function reloadWith(actor, load, text)
    local from = wl.hash
    local ok, err = load(text)
    local code = not ok and "whitelist_invalid" or nil
    X.emit("admin.whitelist", { field = "reload", after = ok and wl.counts.categories or nil,
        errorCode = code, errorDetail = err, actor = actor })
    X.audit({ action = "whitelist", target = "file", field = "reload", ok = ok,
        from = from, to = ok and wl.hash or nil,
        errorCode = code, errorDetail = err, admin = actor })
    return ok, err, ok and wl.hash ~= from      -- third: the lists are no longer the ones before
end

function Codec.reload(actor)
    local ok, err = reloadWith(actor, Codec.load)
    return ok, err
end

-- an open picker re-asks for its candidates, as after an administrator's reload
S.watchFile(Codec.FILE, readFile, function() return wl.seen end, function(text)
    local _, _, changed = reloadWith(Codec.FILE_ACTOR, loadText, text)
    if changed then S.broadcast("market.whitelist", { at = EC.now() }) end
end)

-- ---------- item introspection (every call guarded: the harness fakes only what a test needs) ----------

local function call(item, method, ...)
    local fn = item[method]
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, item, ...)
    if ok then return v end
    return nil
end

-- The weapon parts on an item, copied out of the live list (HandWeapon.getAllWeaponParts,
-- HandWeapon.java:1689-1691); {} for anything that is not a weapon.
local function fittedParts(item)
    local list, parts = {}, call(item, "getAllWeaponParts")
    for i = 0, (parts and call(parts, "size") or 0) - 1 do list[#list + 1] = call(parts, "get", i) end
    return list
end
Codec.fittedParts = fittedParts

-- The parts that travel with `item`, inside its snapshot: those of a type whose new copy comes
-- with parts already on (a script OnCreate fitting them, like a mod's skateboard fitting its deck,
-- trucks and wheels). A rebuild runs that OnCreate again, so such parts left with the seller would
-- be a second set. Vanilla's instanceItem fits none (only loot and world generation do,
-- ItemPickerJava.java:1473-1486, RandomizedBuildingBase.java:1063-1080): an ordinary weapon's
-- attachments still go back to the seller (Codec.detachParts) and the weapon travels bare.
-- shortcut: one probe per type; a type whose OnCreate fits parts only sometimes may land on either
-- side, which never duplicates (a rebuild fits exactly the snapshot's parts) - probe several
-- copies if such a mod turns up.
local madeWithParts = {}
local function carriedParts(item)
    local list = fittedParts(item)
    if #list == 0 then return list end
    local fullType = call(item, "getFullType")
    if type(fullType) ~= "string" then return {} end
    local keeps = madeWithParts[fullType]
    if keeps == nil then
        -- a probe that made nothing keeps the parts on until a restart: one transfer, and every
        -- later one, then reads the type the same way, and a rebuild puts on exactly the parts its
        -- snapshot names, so none are doubled
        local made, fresh = pcall(instanceItem, fullType)
        keeps = not made or fresh == nil or #fittedParts(fresh) > 0
        madeWithParts[fullType] = keeps
    end
    return keeps and list or {}
end
Codec.carriedParts = carriedParts

local function fluidOf(item)
    local fc = call(item, "getFluidContainer")
    if not fc then return nil end
    local ok, info = pcall(function()
        local f = fc:getPrimaryFluid()
        return { name = f and f:getFluidTypeString() or "", amount = fc:getAmount() }
    end)
    if ok and type(info) == "table" then return info end
    return nil
end

-- The recipes a copy teaches when they are its own and not its script's: a schematic or a recipe
-- clipping rolls them at creation and names itself after a single one (ItemCodeOnCreate.java:352-405),
-- and Literature.save keeps them (Literature.java:311-317); a fresh copy would roll others.
-- A list, nil when the copy has none of its own, false when it is more than a snapshot carries.
local function ownRecipes(item)
    local list = call(item, "getLearnedRecipes")
    local n = list and call(list, "size") or 0
    if n == 0 then return nil end
    local script = call(item, "getScriptItem")
    local base = script and call(script, "getLearnedRecipes")
    local out, same = {}, base ~= nil and call(base, "size") == n
    for i = 0, n - 1 do
        local r = call(list, "get", i)
        out[i + 1] = r
        if same and call(base, "get", i) ~= r then same = false end
    end
    if same then return nil end
    if n > Codec.RECIPES_MAX then return false end
    for i = 1, n do
        if type(out[i]) ~= "string" or #out[i] > Codec.MODDATA_STRING_MAX then return false end
    end
    return out
end

-- Sandbox FoodRotSpeed -> the multiplier Food.getFoodRotSpeed() applies (Food.java:724-732; the
-- method itself is private, the enum is the sandbox option "FoodRotSpeed").
local ROT_SPEED = { [1] = 1.7, [2] = 1.4, [3] = 1.0, [4] = 0.7, [5] = 0.4 }
local function rotSpeed()
    local ok, v = pcall(function() return getSandboxOptions():getOptionByName("FoodRotSpeed"):getValue() end)
    return (ok and ROT_SPEED[v]) or 1.0
end

-- In-game world clock in hours (GameTime.java:901); food ages by this clock (Food.java:739-786).
local function worldHours()
    local ok, v = pcall(function() return getGameTime():getWorldAgeHours() end)
    if ok and type(v) == "number" then return v end
    return nil
end

-- Bounded deep copy of a modData table (string/number/boolean/table only, the types Global
-- ModData can hold, KahluaTableImpl.java:365-404). Returns copy, leaves; nil when the data is
-- deeper or larger than the snapshot may carry. Our own claim stamp is skipped on purpose.
-- `keyMax`: a string key longer than this is too big as well (the state check passes it; a
-- snapshot already taken is rebuilt with whatever keys it has).
local function copyModData(md, depth, leaves, keyMax)
    local copy = {}
    for k, v in pairs(md) do
        local kt = type(k)
        if keyMax and kt == "string" and #k > keyMax then return nil end
        if (kt == "string" or kt == "number") and not (depth == 0 and (k == EC.PLAYER_MODDATA_KEY or k == Codec.PART_LINK)) then
            local t = type(v)
            if t == "number" or t == "boolean" or t == "string" then
                if t == "string" and #v > Codec.MODDATA_STRING_MAX then return nil end
                leaves = leaves + 1
                if leaves > Codec.MODDATA_MAX_LEAVES then return nil end
                copy[k] = v
            elseif t == "table" then
                if depth + 1 >= Codec.MODDATA_MAX_DEPTH then return nil end
                local sub
                sub, leaves = copyModData(v, depth + 1, leaves, keyMax)
                if sub == nil then return nil end
                copy[k] = sub
            end
            -- functions / userdata cannot live in ModData either: dropped like the engine would
        end
    end
    return copy, leaves
end

-- ---------- clothing ----------
-- Per-part state lives in the ItemVisual as one byte per BloodBodyPartType (holes / patch visuals
-- are 0 or 255, blood / dirt 0-255); the snapshot keeps holes and patch visuals as bit masks and
-- blood / dirt as two hex digits per part, so a fully torn, bloody, dirty shirt costs a handful of
-- journal leaves instead of ~90 (ECRecoveryJournal J.PACK_LEAVES_MAX = 128).
local parts = nil
local function bodyParts()
    if parts then return parts end
    local ok, list = pcall(function()
        local out = {}
        for i = 0, BloodBodyPartType.MAX:index() - 1 do out[#out + 1] = BloodBodyPartType.FromIndex(i) end
        return out
    end)
    if ok and type(list) == "table" and #list > 0 then parts = list end
    return parts
end

local function hasBit(mask, i)
    return type(mask) == "number" and math.floor(mask / 2 ^ (i - 1)) % 2 == 1
end

local function hexByte(text, i)
    if type(text) ~= "string" then return 0 end
    return tonumber(string.sub(text, i * 2 - 1, i * 2), 16) or 0
end

-- ClothingPatch(tailorLvl, fabricType, hasHole) derives its defences from the level
-- (Clothing.java:1419-1428; fabric maxima :1470-1473). Lua cannot read tailorLvl or hasHole:
-- only static fields are exposed (LuaJavaClassExposer.java:299-311) and the reflection globals
-- are debug-only (LuaManager.java:1671-1677). The level is recovered as the lowest one that gives
-- the same defences (it has no other effect: it is only saved and synced); integer arithmetic
-- here equals the engine's float arithmetic for every level 0-127 (checked against the JVM).
local FABRIC = { [1] = { 5, 0 }, [2] = { 10, 5 }, [3] = { 20, 10 } }
local function patchLevel(fabric, scratch, bite)
    local f = FABRIC[fabric]
    if not f then return nil end
    for lvl = 1, 10 do
        local s = math.max(1, math.floor(f[1] * lvl / 10))
        local b = f[2] > 0 and math.max(1, math.floor(f[2] * lvl / 10)) or 0
        if s == scratch and b == bite then return lvl end
    end
    return nil
end

-- A patch sewn over a hole also remembers the condition it gave back (conditionGain) and takes it
-- away again when it is removed (Clothing.java:999-1006, 1101-1106). addPatchForSync cannot set
-- that field (:1065-1072), so a rebuilt copy would lose it - and accepting the loss opens a loop:
-- patch a hole, list and cancel, remove the patch without losing condition, patch again, the same
-- free-repair class a17479c closed for heads and edges. Such clothing is refused. Whether a patch
-- covers a hole is read the one way Lua can: share the patch map with a probe whose own scratch
-- defence is non-zero (copyPatchesTo only assigns the reference, :1132-1134; nothing is written)
-- and ask getDefForPart, which returns the patch's defence alone for a hole patch and adds the
-- garment's own for padding (:944-981). Anything that does not match either is refused too.
Codec.PATCH_PROBE = "Base.Trousers_Denim"   -- ScratchDefense 20, no neck modifier
local function patchesCarried(item)
    local list = bodyParts()
    if not list then return false end
    local probe, base = nil, nil
    for _, part in ipairs(list) do
        local p = call(item, "getPatchType", part)
        if p then
            local scratch = call(p, "getScratchDefense")
            if not patchLevel(call(p, "getFabricType"), scratch, call(p, "getBiteDefense")) then return false end
            if not probe then
                probe = instanceItem(Codec.PATCH_PROBE)
                if not probe then return false end
                call(item, "copyPatchesTo", probe)
                if call(probe, "getPatchType", part) == nil then return false end
                base = call(probe, "getScratchDefense")
                if type(base) ~= "number" or base <= 0 then return false end
            end
            if call(probe, "getDefForPart", part, false, false) ~= base + scratch then return false end
        end
    end
    return true
end

local function colorOf(c)
    if c == nil then return nil end
    local ok, v = pcall(function() return { r = c:getRedFloat(), g = c:getGreenFloat(), b = c:getBlueFloat(), a = c:getAlphaFloat() } end)
    if ok then return v end
    return nil
end

-- Clothing state that is not the default of a fresh copy, plus its look. The look (hue, tint,
-- texture choices, decal) is rolled on the first getVisual of every new instance, so it is always
-- stored, kept apart in s.look and left out of the buyback comparison.
local function clothSnapshot(item, s)
    -- clothing, and anything else a ClothingItem dresses (bags: their look is rolled the same way and
    -- saved with them, InventoryItem.save writes the visual; InventoryItem.java:2323-2339)
    if call(item, "IsClothing") ~= true and call(item, "getClothingItem") == nil then return end
    local c, any = {}, false
    local vis, list = call(item, "getVisual"), bodyParts()
    if vis and list then
        local masks = { holes = "getHole", basic = "getBasicPatch", denim = "getDenimPatch", leather = "getLeatherPatch" }
        for key, getter in pairs(masks) do
            local mask = 0
            for i, part in ipairs(list) do
                if (call(vis, getter, part) or 0) > 0 then mask = mask + 2 ^ (i - 1) end
            end
            if mask > 0 then c[key] = mask; any = true end
        end
        for _, key in ipairs({ "blood", "dirt" }) do
            local getter = key == "blood" and "getBlood" or "getDirt"
            local hex, set = {}, false
            for i, part in ipairs(list) do
                local b = math.floor((call(vis, getter, part) or 0) * 255 + 0.5)
                hex[i] = string.format("%02x", b)
                if b > 0 then set = true end
            end
            if set then c[key] = table.concat(hex); any = true end
        end
        local patches = {}
        for i, part in ipairs(list) do
            local p = call(item, "getPatchType", part)
            if p then
                local fabric = call(p, "getFabricType")
                local lvl = patchLevel(fabric, call(p, "getScratchDefense"), call(p, "getBiteDefense"))
                if lvl then patches[#patches + 1] = (i - 1) .. ":" .. fabric .. ":" .. lvl end
            end
        end
        if #patches > 0 then c.patches = table.concat(patches, ","); any = true end
        local look = {
            hue = call(vis, "getHue"),
            tint = colorOf(call(vis, "getTint")),
            base = call(vis, "getBaseTexture"),
            choice = call(vis, "getTextureChoice"),
            decal = call(vis, "getDecal", call(item, "getClothingItem")),
        }
        if type(look.hue) ~= "number" or look.hue ~= look.hue or look.hue == math.huge then look.hue = nil end
        if type(look.base) == "number" and look.base < 0 then look.base = nil end
        if type(look.choice) == "number" and look.choice < 0 then look.choice = nil end
        if type(look.decal) ~= "string" or look.decal == "" or #look.decal > Codec.MODDATA_STRING_MAX then look.decal = nil end
        s.look = look
    end
    for key, getter in pairs({ bloodLv = "getBloodLevel", dirtLv = "getDirtiness", wet = "getWetness" }) do
        local v = call(item, getter)
        if type(v) == "number" and v > 0 then c[key] = v; any = true end
    end
    if call(item, "isCustomColor") == true then
        c.color = { r = call(item, "getR"), g = call(item, "getG"), b = call(item, "getB"), a = call(item, "getA") }
        any = true
    end
    if any then s.cloth = c end
end

-- Order: per-part visuals, then the overall levels (setBlood does not recompute them), then the
-- patch map, then the look over what the fresh copy rolled. Blood / dirt go back as (b + 0.5) / 255
-- because the setter truncates amount * 255 (ItemVisual.java:582-606) and b / 255 may land just
-- under b.
local function clothRebuild(item, s)
    local c = type(s.cloth) == "table" and s.cloth or {}
    local vis, list = call(item, "getVisual"), bodyParts()
    if vis and list then
        for i, part in ipairs(list) do
            if hasBit(c.holes, i) then call(vis, "setHole", part) end
            if hasBit(c.basic, i) then call(vis, "setBasicPatch", part) end
            if hasBit(c.denim, i) then call(vis, "setDenimPatch", part) end
            if hasBit(c.leather, i) then call(vis, "setLeatherPatch", part) end
            local b, d = hexByte(c.blood, i), hexByte(c.dirt, i)
            if b > 0 then call(vis, "setBlood", part, (b + 0.5) / 255) end
            if d > 0 then call(vis, "setDirt", part, (d + 0.5) / 255) end
        end
        local look = s.look
        if type(look) == "table" then
            if type(look.hue) == "number" then call(vis, "setHue", look.hue) end
            local t = look.tint
            if type(t) == "table" and type(t.r) == "number" then
                pcall(function() vis:setTint(ImmutableColor.new(t.r, t.g, t.b, t.a or 1)) end)
            end
            if type(look.base) == "number" then call(vis, "setBaseTexture", look.base) end
            if type(look.choice) == "number" then call(vis, "setTextureChoice", look.choice) end
            if type(look.decal) == "string" then call(vis, "setDecal", look.decal) end
        end
    end
    if type(c.bloodLv) == "number" then call(item, "setBloodLevel", c.bloodLv) end
    if type(c.dirtLv) == "number" then call(item, "setDirtiness", c.dirtLv) end
    if type(c.wet) == "number" then call(item, "setWetness", c.wet) end
    for idx, fabric, lvl in string.gmatch(c.patches or "", "(%d+):(%d+):(%d+)") do
        call(item, "addPatchForSync", tonumber(idx), tonumber(lvl), tonumber(fabric), false)
    end
    local col = c.color
    if type(col) == "table" and type(col.r) == "number" then
        pcall(function() item:setColor(Color.new(col.r, col.g, col.b, col.a or 1)) end)
        call(item, "setCustomColor", true)
    end
end

-- A map's region (MapItem.mapId, saved with it, MapItem.java:147-159) when it is not the one its
-- script gives every new copy (Item.java:1806-1812; the plain Base.Map rolls one), else nil.
local function ownMapId(item)
    local mapId = call(item, "getMapID")
    if type(mapId) ~= "string" or mapId == "" then return nil end
    local script = call(item, "getScriptItem")
    if script ~= nil and mapId == call(script, "getMapID") then return nil end
    return mapId
end

-- What a recipe gives a hand-built set: its own reach, loudness, band, battery drain and tier
-- (RecipeCodeOnCreate.radioCraft, RecipeCodeOnCreate.java:569-589), where every other copy has its
-- script's (Item.java:1780-1800); DeviceData.save keeps them (DeviceData.java:1249-1284).
-- { snapshot key, getter, setter, scale }: setUseDelta keeps a sixtieth of what it is given
-- (:597-599), so the snapshot holds that reading times 60 - the value the setter takes. Two of
-- these are floats: Codec.signature compares them in full.
local DEVICE_BUILD = {
    { "transmitRange", "getTransmitRange", "setTransmitRange" },
    { "volumeRange", "getBaseVolumeRange", "setBaseVolumeRange" },
    { "minChannel", "getMinChannelRange", "setMinChannelRange" },
    { "maxChannel", "getMaxChannelRange", "setMaxChannelRange" },
    { "useDelta", "getUseDelta", "setUseDelta", 60 },
    { "highTier", "getIsHighTier", "setIsHighTier" },
}
local BUILD_KEY = {}
for _, f in ipairs(DEVICE_BUILD) do BUILD_KEY[f[1]] = true end

local function buildReading(dev, f)
    local v = call(dev, f[2])
    if f[4] and type(v) == "number" then v = v * f[4] end
    return v
end

-- A new copy's build readings, from one fresh copy per fullType (false when none can be made
-- here), the way isCanonical and the preview keep theirs.
local deviceBase = {}
local function deviceBaseOf(fullType)
    if type(fullType) ~= "string" then return false end
    local base = deviceBase[fullType]
    if base == nil then
        base = false
        local fresh = instanceItem(fullType)
        local dev = fresh and call(fresh, "getDeviceData")
        if dev then
            base = {}
            for _, f in ipairs(DEVICE_BUILD) do base[f[1]] = buildReading(dev, f) end
        end
        deviceBase[fullType] = base
    end
    return base
end

-- Writes into `d` the build readings of `dev` that are not a new copy's: a set off the shelf keeps
-- the snapshot it always had, so new copies still share one signature.
local function buildReadings(dev, fullType, d)
    local base = deviceBaseOf(fullType)
    if not base then return end
    for _, f in ipairs(DEVICE_BUILD) do
        local v = buildReading(dev, f)
        if v ~= nil and v == v and v ~= base[f[1]] then d[f[1]] = v end
    end
end

-- The channels a device has saved, in their order: { { name, freq }, ... }. Every new copy rolls
-- its own (DeviceData.generatePresets, DeviceData.java:122-184), the native panel lets the player
-- add, rename and delete them, repeats included (RWMChannel.lua:88-160), and they are saved with
-- the device (DevicePresets.java:119-128). nil when the item keeps no such list, false when the
-- list is more than a snapshot carries.
local function savedChannels(item)
    local dev = call(item, "getDeviceData")
    local presets = dev and call(dev, "getDevicePresets")
    local list = presets and call(presets, "getPresets")
    local n = list and call(list, "size")
    if type(n) ~= "number" then return nil end
    if n > Codec.PRESETS_MAX then return false end
    local out = {}
    for i = 0, n - 1 do
        local entry = call(list, "get", i)
        local name, freq = entry and call(entry, "getName"), entry and call(entry, "getFrequency")
        if type(name) ~= "string" or #name > Codec.MODDATA_STRING_MAX or type(freq) ~= "number" then return false end
        out[i + 1] = { name = name, freq = freq }
    end
    return out
end

-- A fresh item for a snapshot. Picked-up furniture has no script of its own: it is made from
-- "Moveables.<sprite>" (InventoryItemFactory.java:87-92), but answers getFullType with the module
-- of the shared Base.Moveable script ("Base.<sprite>", :144-150), which instanceItem cannot make
-- again - so its sprite is kept apart (Codec.snapshot) and the item is made from that. Neither is
-- made when its mod is gone: the engine would hand out a Base item of the same short name
-- (EC.itemScript), or furniture that shows nothing (Moveable.ReadFromWorldSprite leaves no sprite).
local function freshOf(s)
    if type(s.sprite) == "string" then
        local item = instanceItem("Moveables." .. s.sprite)
        return item and call(item, "getWorldSprite") == s.sprite and item or nil
    end
    local script, failed = EC.itemScript(s.type)
    return script and instanceItem(s.type) or nil, failed
end

-- The sprite of picked-up furniture without a script of its own, nil for anything else.
local function pieceSprite(item, fullType)
    local sprite = call(item, "getWorldSprite")
    if type(sprite) == "string" and sprite ~= "" and ScriptManager.instance:FindItem(fullType) == nil then return sprite end
    return nil
end
local madeSprites = {}      -- sprites this server made a piece from
-- shortcut: an entry per amount seen until the server restarts, cap it if a host ever sees it grow
local heldFluids = {}       -- "type|liquid|amount" a new item here was made with

-- State an item must not be in to leave a backpack through us, whatever the list says. Returns
-- ok, reason. Vanilla itself writes modData (customName, condition:<type>,
-- InventoryItem.java:3253-3256, 3262-3271), so a mod-data key is never a reason by itself: the
-- data travels in the snapshot and only an oversized blob is refused (moddata_too_big).
-- `carriesContents`: the caller moves a container's contents itself (a unique type's mod,
-- Codec.snapshotItem opts.contents), so container_not_empty - and only that - is skipped.
-- `fitted`: a part riding inside its weapon (carriedParts), whose favourite mark cannot be taken
-- off while it is on, so that mark - and only that - is skipped.
local function stateOf(item, carriesContents, fitted)
    -- A force-drop heavy item (generator, anvil, ore: InventoryItem.java:534-538) is only ever
    -- carried with both hands on it (ISEquipHeavyItem.lua:59-86), so held is its normal state:
    -- the list-out empties the hands before it removes the item (ECMailbox M.takeOut).
    if call(item, "isEquipped") == true and call(item, "isForceDropHeavyItem") ~= true then return false, "equipped" end
    if not fitted and call(item, "isFavorite") == true then return false, "favorite" end
    if call(item, "isBroken") == true then return false, "broken" end
    if call(item, "isRotten") == true then return false, "perishable" end
    local md = call(item, "getModData")
    -- a fitted part this mod delivered has a source of its own: it cannot ride inside another unit
    -- (ECRecovery carriedOrigins checks it again at the commit)
    if fitted and type(md) == "table" and md[EC.PLAYER_MODDATA_KEY] ~= nil then return false, "part_stamped" end
    if type(md) == "table" and copyModData(md, 0, 0, Codec.MODDATA_STRING_MAX) == nil then return false, "moddata_too_big" end
    if ownRecipes(item) == false then return false, "moddata_too_big" end
    -- Refused, not dropped: pages of up to 16 384 characters and their lock, applied poison and an
    -- egg's genome would all vanish in the rebuild; so would spices or ingredients past what a
    -- snapshot carries.
    if call(item, "isEmptyPages") == false or call(item, "getLockedBy") ~= nil then return false, "written" end
    local poison = call(item, "getPoisonPower")
    if type(poison) == "number" and poison > 0 then return false, "poisoned" end
    local extra = call(item, "getExtraItems")
    if extra ~= nil and (call(extra, "size") or 0) > Codec.SPICES_MAX then return false, "too_many_ingredients" end
    local spices = call(item, "getSpices")
    if spices ~= nil and (call(spices, "size") or 0) > Codec.SPICES_MAX then return false, "too_many_ingredients" end
    if call(item, "isFertilized") == true then return false, "fertilized" end
    if call(item, "IsClothing") == true and (call(item, "getPatchesNumber") or 0) > 0 and not patchesCarried(item) then
        return false, "clothing_patch"
    end
    -- A disc or tape inside a device cannot be carried: the medium's item type (DeviceData.mediaItem,
    -- DeviceData.java:84) has no getter, and setMediaIndex(short) (:1318) cannot be called from Lua at
    -- all - the converter maps primitive short to itself (KahluaConverterManager.java:206), so no
    -- number converts. The rebuilt device would come out empty and the disc would be gone.
    local dev = call(item, "getDeviceData")
    if dev and call(dev, "hasMedia") == true then return false, "device_media" end
    -- nor are more saved channels, or a longer name for one, than a snapshot keeps (savedChannels)
    if savedChannels(item) == false then return false, "moddata_too_big" end
    -- A stash map (StashSystem.doStashItem, StashSystem.java:148-191) is a city map with the stash's
    -- markers printed into its symbols, which Lua cannot read (MapItem.getSymbols is @HiddenFromLua,
    -- MapItem.java:142-145), and a stash link that spawns the cache when it is read
    -- (InventoryItem.doBuildingStash, :3656-3663): a rebuild would hand over a plain map.
    local stash = call(item, "getStashMap")
    if type(stash) == "string" and stash ~= "" then return false, "stash_map" end
    -- a piece loads with its sprite's name even when the tiles are gone (Moveable.java:384-396), but it
    -- could never be made again, nor could one whose name a snapshot cannot hold
    local sprite = pieceSprite(item, call(item, "getFullType"))
    if sprite and not madeSprites[sprite] then
        if #sprite > Codec.MODDATA_STRING_MAX or not freshOf({ sprite = sprite }) then return false, "invalid_item" end
        madeSprites[sprite] = true
    end
    -- a region the snapshot cannot carry (longer than any string it keeps) would come back as another
    local mapId = ownMapId(item)
    if mapId and #mapId > Codec.MODDATA_STRING_MAX then return false, "moddata_too_big" end
    -- The snapshot keeps one fluid and the total (fluidOf): a mixture (FluidContainer.isMixture,
    -- FluidContainer.java:855-857) would come back as the whole amount of its primary fluid.
    local fc = call(item, "getFluidContainer")
    if fc and call(fc, "isMixture") == true then return false, "fluid_mixture" end
    -- an old bottle keeps what its changed script no longer takes: no new one could be handed back with it
    local fluid = fc and fluidOf(item)
    if fluid and fluid.amount > 0 then
        local fullType = call(item, "getFullType")
        -- by amount: a new one may come with exactly this much in it and take no more of it
        local key = tostring(fullType) .. "|" .. fluid.name .. "|" .. tostring(fluid.amount)
        -- only a yes is kept: an item that failed to be made once may come the next time
        if not heldFluids[key] then
            if Codec.canRebuild({ type = fullType, sprite = sprite, fluid = fluid }) ~= true then return false, "item_unavailable" end
            heldFluids[key] = true
        end
    end
    -- the parts that travel inside it (carriedParts) must pass on their own, and the whole snapshot
    -- must still fit the recovery journal (128 values)
    local carried = carriedParts(item)
    if #carried > Codec.PARTS_MAX then return false, "moddata_too_big" end
    for _, part in ipairs(carried) do
        -- the snapshot keys a part by its own slot name: one without it would leave with the item unrecorded
        local slot = call(part, "getPartType")
        if type(slot) ~= "string" or slot == "" then return false, "moddata_too_big" end
        local pass, reason = stateOf(part, nil, true)
        if not pass then return false, reason end
    end
    local J = S.RecoveryJournal
    if #carried > 0 and J ~= nil and J.packable ~= nil and not J.packable(Codec.snapshot(item)) then
        return false, "moddata_too_big"
    end
    -- A bag's contents and a key ring's keys are items of their own (with our stamps on them), and
    -- the bag saves them with itself (InventoryContainer.java:57-60): only an empty one leaves, so
    -- nothing inside can be rebuilt away or sold off with it.
    if carriesContents ~= true then
        local inner = call(item, "getInventory")
        if inner ~= nil and call(inner, "isEmpty") ~= true then return false, "container_not_empty" end
        local keys = call(item, "getKeys")
        if keys ~= nil and call(keys, "isEmpty") ~= true then return false, "container_not_empty" end
    end
    return true
end
function Codec.stateCheck(item, carriesContents)
    return stateOf(item, carriesContents, false)
end

-- Item types another mod keeps out of every trading channel (MinidoracatEconomy.v1.blockItemType,
-- API rev 5): fullType -> the modId that asked. Kept outside `wl`, so a whitelist load never
-- clears it, and read before the whitelist, so no admin type or category opens a blocked type.
-- Only player intake is refused (market, auction, buy orders, the shop's buyback); what the
-- server itself hands out (shop stock, mail, restores) is not checked.
Codec.blockedTypes = Codec.blockedTypes or {}

local function validType(fullType)
    return type(fullType) == "string" and #fullType <= 128 and string.find(fullType, "^[^%.%s]+%.[^%s]+$") ~= nil
end
local function validMod(modId)
    return type(modId) == "string" and modId ~= "" and #modId <= 64
end

-- true, or false and invalid_type / invalid_mod. Idempotent; the first mod to block a type keeps it.
function Codec.blockItemType(fullType, modId)
    if not validType(fullType) then return false, "invalid_type" end
    if not validMod(modId) then return false, "invalid_mod" end
    if Codec.blockedTypes[fullType] == nil then
        Codec.blockedTypes[fullType] = modId
        EC.log("item type " .. fullType .. " is blocked from trading by " .. modId)
    end
    return true
end

-- Item types another mod trades through us one item at a time (MinidoracatEconomy.v1.
-- registerUniqueItemType, API rev 6): fullType -> { mod = modId, handler }. Such an item's state
-- lives with that mod under the item's id (a loaded vehicle capsule and its cargo), which the
-- snapshot rebuild changes. The mod hands a payload (`ext`) to escrow; it rides inside the
-- snapshot as s.unique = { mod, ext } and comes back to the mod with every item rebuilt from it,
-- before that item is placed anywhere (Codec.rebuild), so the mod can give it its id and contents
-- back. Only the market and auctions take one ("market" / "auction" channels), always one per lot;
-- buy orders refuse the type (rule "unique") and the buyback too (ECShop, error "unique"). Kept
-- outside `wl` like blockedTypes; an admin's excludeTypes entry still wins.
Codec.uniqueTypes = Codec.uniqueTypes or {}
Codec.UNIQUE_CHANNELS = { market = true, auction = true }
Codec.UNIQUE_EXT_MAX = 4096       -- encoded payload
Codec.UNIQUE_VIEW_MAX = 1024      -- encoded ext.view (sent with every listing row)
Codec.UNIQUE_DETAIL_MAX = 512     -- encoded refusal detail (sent to the refused player)

-- The rule a part travelling inside `item` (carriedParts) breaks on every intake, the buyback
-- included: "blocked" when another mod blocked its type or registered it as unique (such a type
-- travels only on its own) - the unique wording names one channel, this one holds on all; nil
-- when none does.
function Codec.carriedRefusal(item)
    for _, part in ipairs(carriedParts(item)) do
        local partType = call(part, "getFullType")
        if Codec.blockedTypes[partType] or Codec.uniqueTypes[partType] then return "blocked" end
    end
    return nil
end

-- true, or false and invalid_type / invalid_mod / invalid_handler / taken (another mod registered
-- or blocked the type). The same mod registering again replaces its handler; a type that very mod
-- had blocked (Codec.blockItemType) is unblocked by it.
function Codec.registerUniqueItemType(fullType, modId, handler)
    if not validType(fullType) then return false, "invalid_type" end
    if not validMod(modId) then return false, "invalid_mod" end
    if type(handler) ~= "table" or type(handler.check) ~= "function" or type(handler.escrow) ~= "function"
        or type(handler.rebuilt) ~= "function" or (handler.aborted ~= nil and type(handler.aborted) ~= "function") then
        return false, "invalid_handler"
    end
    local held, blocker = Codec.uniqueTypes[fullType], Codec.blockedTypes[fullType]
    if (held and held.mod ~= modId) or (blocker and blocker ~= modId) then return false, "taken" end
    Codec.blockedTypes[fullType] = nil
    if not held then EC.log("item type " .. fullType .. " is traded one by one through " .. modId) end
    Codec.uniqueTypes[fullType] = { mod = modId, handler = handler }
    return true
end

-- One handler method in pcall: true and its two results, or false when the method is missing or
-- raised (logged) - an error counts as a refusal.
local function uniqueCall(entry, name, ...)
    local fn = entry.handler[name]
    if type(fn) ~= "function" then return false end
    local ok, a, b = pcall(fn, ...)
    if not ok then
        EC.log("unique item handler " .. name .. " of " .. entry.mod .. " failed: " .. tostring(a))
        return false
    end
    return true, a, b
end

-- A copy of `v` exactly as JSON carries it, or nil when its encoding is longer than `max` or it is
-- nothing JSON holds (EC.jsonEncode writes null for a function or userdata). The copy is what gets
-- stored or sent, so nothing the mod keeps a reference to can change it afterwards.
local function jsonCopy(v, max)
    local ok, text = pcall(EC.jsonEncode, v)
    if not ok or type(text) ~= "string" or #text > max then return nil end
    local copy = EC.jsonDecode(text)
    if copy == EC.JSON_NULL then return nil end
    return copy
end

-- A refusal detail as the client may receive it: a table, small, JSON only; anything else is dropped.
local function uniqueDetail(detail)
    local copy = type(detail) == "table" and jsonCopy(detail, Codec.UNIQUE_DETAIL_MAX) or nil
    return type(copy) == "table" and copy or nil
end

-- pass, reason[, rule[, detail]]: a not_whitelisted refusal also says which rule refused the item,
-- so the picker can say what would change the answer -- "excluded" (the item itself is on
-- excludeTypes), "blocked" (another mod blocked the type, Codec.blockItemType), "unique" (a unique
-- type outside the market and auctions), "fixed" (EC.LISTING_FIXED_TYPES, live animals: never,
-- whatever the file says) or "category" (its EC.itemCategory is not on the list; the picker names
-- that category). A successful "direct" row is for listings only, never buy-order payment.
-- `player` and `channel` name the intake. A unique type (above) on the "market" or "auction"
-- channel skips the whitelist (its mod declared it tradeable) and container_not_empty (the mod
-- carries the contents), and its handler's check(item, player, channel) is asked last: a refusal
-- or an error is unique_refused with the handler's detail as the fourth value.
function Codec.check(item, ...)
    local player, channel = ...
    local fullType = call(item, "getFullType")
    if type(fullType) ~= "string" then return false, "invalid_item" end
    if wl.excludeTypes[fullType] then return false, "not_whitelisted", "excluded" end
    if Codec.blockedTypes[fullType] then return false, "not_whitelisted", "blocked" end
    -- a part travelling inside the item (carriedParts) is part of it: an excluded, blocked or unique
    -- type does not leave fitted on something else
    for _, part in ipairs(carriedParts(item)) do
        if wl.excludeTypes[call(part, "getFullType")] then return false, "not_whitelisted", "excluded" end
    end
    local partRule = Codec.carriedRefusal(item)
    if partRule then return false, "not_whitelisted", partRule end
    local unique = Codec.uniqueTypes[fullType]
    if unique and not Codec.UNIQUE_CHANNELS[channel] then return false, "not_whitelisted", "unique" end
    local script = call(item, "getScriptItem")
    if EC.isFixedType(script) then return false, "not_whitelisted", "fixed" end
    local direct = false
    if not unique and not wl.types[fullType] and not wl.categories[EC.itemCategory(item)] then
        -- Direct listing is temporary. Never change the rules used for orders or pending cases.
        local requests = EC.ListingRequests
        if not Codec.UNIQUE_CHANNELS[channel] or not requests or not requests.direct() or not Codec.currentRuleRev() then
            return false, "not_whitelisted", "category"
        end
        local eligible, category = Codec.requestableType(fullType)
        if not eligible or category ~= EC.itemCategory(item) then return false, "not_whitelisted", "category" end
        direct = true
    end
    local pass, reason = Codec.stateCheck(item, unique ~= nil)
    if pass and direct then return true, nil, "direct" end
    if not pass or not unique then return pass, reason end
    local called, verdict, detail = uniqueCall(unique, "check", item, player, channel)
    if called and verdict == true then return true end
    return false, "unique_refused", nil, called and uniqueDetail(detail) or nil
end

-- The whitelist verdict for an item type with no object in hand (a buy order names the item it
-- wants before anybody owns one): the same rules as Codec.check, read off the script, so
-- nothing is instanced. A type the server has no script for is unknown_item - a picked-up piece
-- of furniture (`Base.<sprite>`, no script of its own) is refused here for that reason.
-- Returns true, or false, the reason and (not_whitelisted) the rule.
function Codec.typeAllowed(fullType)
    if type(fullType) ~= "string" or fullType == "" or #fullType > 128 then return false, "unknown_item" end
    local script = EC.itemScript(fullType)
    if script == nil then return false, "unknown_item" end
    if wl.excludeTypes[fullType] then return false, "not_whitelisted", "excluded" end
    if Codec.blockedTypes[fullType] then return false, "not_whitelisted", "blocked" end
    if Codec.uniqueTypes[fullType] then return false, "not_whitelisted", "unique" end
    if EC.isFixedType(script) then return false, "not_whitelisted", "fixed" end
    if not wl.types[fullType] and not wl.categories[EC.itemCategory(script)] then return false, "not_whitelisted", "category" end
    return true
end

-- ---------- listing requests (ECListingRequests) and category batches ----------

Codec.BATCH_MAX = 1024     -- categories in one admin batch (the item universe has a few hundred)

-- A table that is exactly an array of 1..max values (no other keys, no holes): its length, or nil.
-- The client builds these packets.
local function strictArray(t, max)
    if type(t) ~= "table" then return nil end
    local n, count = #t, 0
    for k in pairs(t) do
        if type(k) ~= "number" or k ~= math.floor(k) or k < 1 or k > n then return nil end
        count = count + 1
    end
    if count ~= n or n == 0 or n > max then return nil end
    return n
end

local function strictFlag(value)
    if type(value) ~= "boolean" then error("unreadable script flag") end
    return value
end

local function strictType(script, name)
    local t = ItemType ~= nil and ItemType[name] or nil
    if t == nil then error("ItemType." .. name .. " unavailable") end
    return strictFlag(script:isItemType(t))
end
-- category, weapon part, fixed class (EC.LISTING_FIXED_TYPES), hidden or obsolete - read strictly:
-- raises when any of it cannot be read. EC.isFixedType and EC.classCategory answer "not fixed" /
-- "Item" when the script cannot be asked, which must not open anything here.
local function strictFacts(script)
    local hidden = strictFlag(script:isHidden()) or strictFlag(script:getObsolete())
    if select("#", script:getDisplayCategory()) ~= 1 then error("unreadable category") end
    local fixed = false
    for _, name in ipairs(EC.LISTING_FIXED_TYPES) do
        if strictType(script, name) then fixed = true end
    end
    local isPart = strictType(script, "WEAPON_PART")
    local category = EC.itemCategory(script)
    if type(category) ~= "string" or category == "" or #category > 128 or string.find(category, "%c") then
        error("category unreadable")
    end
    return category, isPart, fixed, hidden
end

-- May players ask for this one item type to be opened? ok, category, reason. The category is
-- EC.itemCategory of its script (nil when there is none or it cannot be read). Refused with reason
-- "allowed" when Codec.typeAllowed already lets it through, "blocked" when no request may open it
-- (excluded, blocked or unique type, fixed class, a weapon part, a hidden or obsolete script) and
-- "missing" for a removed script; "unknown" for a failed lookup, which must not close a case.
function Codec.requestableType(fullType)
    if type(fullType) ~= "string" or #fullType > 128 or not string.match(fullType, "^[%w_%-]+%.[%w_%.%-]+$") then
        return false, nil, "unknown"
    end
    local ok, script = pcall(function()
        local function found(...)
            if select("#", ...) ~= 1 then error("item lookup failed") end
            return (...)
        end
        return found(ScriptManager.instance:FindItem(fullType))
    end)
    if not ok then return false, nil, "unknown" end
    if script == nil then return false, nil, "missing" end
    local read, category, isPart, fixed, hidden = pcall(strictFacts, script)
    if not read then return false, nil, "unknown" end
    if wl.excludeTypes[fullType] or Codec.blockedTypes[fullType] or Codec.uniqueTypes[fullType] or fixed then
        return false, category, "blocked"
    end
    if wl.types[fullType] or wl.categories[category] then return false, category, "allowed" end
    if isPart or hidden then return false, category, "blocked" end
    return true, category
end

-- The same for an item in hand: its type must be requestable and the item itself tradeable as it
-- is now. A failed state check answers that state's code (Codec.stateCheck: container_not_empty,
-- equipped, ...); a part carried inside it that no listing may take is "blocked".
function Codec.requestableItem(item, cache)
    local fullType = item ~= nil and call(item, "getFullType") or nil
    local fact = cache and cache[fullType]
    local ok, category, reason
    if fact then
        ok, category, reason = fact.ok, fact.category, fact.reason
    else
        ok, category, reason = Codec.requestableType(fullType)
        if cache and fullType then cache[fullType] = { ok = ok, category = category, reason = reason } end
    end
    if not ok then return false, category, reason end
    if EC.itemCategory(item) ~= category then return false, category, "unknown" end
    for _, part in ipairs(carriedParts(item)) do
        if wl.excludeTypes[call(part, "getFullType")] then return false, category, "blocked" end
    end
    if Codec.carriedRefusal(item) then return false, category, "blocked" end
    -- equipped in any way, a heavy item held in both hands too (stateCheck lets that one trade)
    if call(item, "isEquipped") == true then return false, category, "equipped" end
    local pass, state = Codec.stateCheck(item, false)
    if not pass then return false, category, state end
    return true, category
end

-- The file as it will be once `types` are allowed: lines, hash, and the file as it is now - or nil,
-- err. Every type must be requestable now (Codec.requestableType) and listed once; the rules must
-- still be the ones the caller decided against (`expectedHash`, Codec.ruleRev) and the file on
-- disk the one loaded.
local function allowPlan(types, expectedHash)
    local n = strictArray(types, Codec.BATCH_MAX)
    if not n or type(expectedHash) ~= "string" then return nil, "invalid_args" end
    local seen, add = {}, {}
    for i = 1, n do
        local ft = types[i]
        if type(ft) ~= "string" or seen[ft] then return nil, "invalid_args" end
        seen[ft] = true
        if not Codec.requestableType(ft) then return nil, "not_eligible" end
        add[i] = ft
    end
    local before = loadedLines()
    if not before or wl.hash ~= expectedHash then return nil, "whitelist_stale" end
    local lists = { categories = wl.lists.categories, types = {}, excludeTypes = wl.lists.excludeTypes }
    for i, v in ipairs(wl.lists.types) do lists.types[i] = v end
    for _, ft in ipairs(add) do lists.types[#lists.types + 1] = ft end
    local lines = docLines(lists)
    return lines, linesHash(lines), before, add
end

-- The rule revision the whitelist will have once Codec.allowTypes(types, expectedHash) is written,
-- or nil, err (invalid_args / not_eligible / whitelist_stale) - the same checks, nothing written.
function Codec.allowHash(types, expectedHash)
    local lines, hash = allowPlan(types, expectedHash)
    if not lines then return nil, hash end
    return hash
end

-- Allows every one of `types` in one write, or none: true, or false, err, uncertain. err is
-- invalid_args / not_eligible / whitelist_stale (nothing written, uncertain false) or
-- file_write_failed, where uncertain says whether the file may have changed (false: it is seen
-- unchanged; true: that cannot be shown - the write may have landed). The listing requests' own
-- write, so not held by requestsBusy; they broadcast market.whitelist themselves.
function Codec.allowTypes(types, expectedHash, actor)
    local lines, err, before, list = allowPlan(types, expectedHash)
    if not lines then return false, err, false end
    local ok, uncertain = commitLines(lines, before)
    if not ok then return false, "file_write_failed", uncertain end
    X.emit("admin.whitelist", { field = "types", targets = list, after = "allow", actor = actor })
    -- the list goes to the audit files only: the ModData ring keeps one short row
    X.audit({ action = "whitelist", target = "types", field = "type", before = "inherit", after = "allow",
        count = #list, admin = actor }, { targets = list })
    return true
end

-- Which display categories an admin batch may open: { categories = sorted names, held = {
-- { category, reason }, ... }, ok = { [name] = true } }. The categories are those of the listed
-- scripts (hidden, obsolete and fixed ones left out, as the admin page's universe). Held instead:
-- one with a weapon part in it, hidden or obsolete ones included ("weapon_part": opening it would
-- open every sight and stock in it), one whose name Codec.update cannot carry ("unknown") - and
-- every one ("unknown") when any script could not be read (strictFacts): that script may be a
-- weapon part in any category. Scanned once (scripts do not change while the server runs, and an
-- unreadable one stays so); a scan with no scripts at all (no script manager yet) is not kept.
local batchScan = nil
local function scanCategories()
    if batchScan then return batchScan end
    local ok, all = pcall(function() return ScriptManager.instance:getAllItems() end)
    local okSize, n = false, 0
    if ok and all ~= nil then okSize, n = pcall(function() return all:size() end) end
    if not okSize or type(n) ~= "number" then n = 0 end
    local listed, part, failed = {}, {}, false
    for i = 0, n - 1 do
        local okGet, script = pcall(function() return all:get(i) end)
        local read, cat, isPart, fixed, hidden = false, nil, false, false, false
        if okGet and script ~= nil then read, cat, isPart, fixed, hidden = pcall(strictFacts, script) end
        if not read then
            failed = true
        else
            if isPart then part[cat] = true end
            if not fixed and not hidden then listed[cat] = true end
        end
    end
    local scan = { categories = {}, held = {}, ok = {} }
    for cat in pairs(listed) do
        if part[cat] then scan.held[#scan.held + 1] = { category = cat, reason = "weapon_part" }
        elseif failed or not validCategory(cat) then scan.held[#scan.held + 1] = { category = cat, reason = "unknown" }
        else
            scan.categories[#scan.categories + 1] = cat
            scan.ok[cat] = true
        end
    end
    EC.sortSafe(scan.categories, function(a, b) return a < b end)
    EC.sortSafe(scan.held, function(a, b) return a.category < b.category end)
    if failed then EC.log("whitelist batch: some item scripts could not be read, no category may be opened in a batch") end
    if n > 0 then batchScan = scan end
    return scan
end

-- What the admin page may offer in a batch (a copy: the reply must not share the cached tables).
function Codec.batchInfo()
    local scan = scanCategories()
    local out = { categories = {}, held = {} }
    for i, cat in ipairs(scan.categories) do out.categories[i] = cat end
    for i, h in ipairs(scan.held) do out.held[i] = { category = h.category, reason = h.reason } end
    return out
end

-- One admin batch over display categories, the client's packet itself: { action = "batch",
-- categories = { name, ... }, allowed = bool, ruleRev = Codec.ruleRev() the page drew from,
-- requestId } and no other key. All or nothing: opening takes only batchInfo's categories (a
-- held one is opened one at a time, Codec.update); closing takes any category, held ones and
-- those the scripts no longer have included. Categories already as asked are skipped; nothing to
-- change is ok with no write. Types and exclusions are never touched. Returns ok, err
-- (invalid_args / whitelist_busy / whitelist_stale / not_eligible / file_write_failed).
Codec.BATCH_KEYS = { action = true, categories = true, allowed = true, ruleRev = true, requestId = true }
function Codec.updateCategories(args, actor)
    if type(args) ~= "table" or type(args.allowed) ~= "boolean" or type(args.ruleRev) ~= "string" then return false, "invalid_args" end
    for k in pairs(args) do
        if not Codec.BATCH_KEYS[k] then return false, "invalid_args" end
    end
    local cats, allowed = args.categories, args.allowed
    local n = strictArray(cats, Codec.BATCH_MAX)
    if not n then return false, "invalid_args" end
    local seen, change = {}, {}
    for i = 1, n do
        local cat = cats[i]
        if type(cat) ~= "string" or cat == "" or #cat > 128 or string.find(cat, "%c") or seen[cat] then return false, "invalid_args" end
        seen[cat] = true
    end
    if requestsBusy() then return false, "whitelist_busy" end
    local before = loadedLines()
    if not before or wl.hash ~= args.ruleRev then return false, "whitelist_stale" end
    local scan = allowed and scanCategories() or nil
    for i = 1, n do
        local cat = cats[i]
        if allowed and not scan.ok[cat] then return false, "not_eligible" end
        if (wl.categories[cat] == true) ~= allowed then change[#change + 1] = cat end
    end
    if #change == 0 then return true end
    local drop, keep = {}, {}
    for _, cat in ipairs(change) do drop[cat] = true end
    for _, cat in ipairs(wl.lists.categories) do
        if not drop[cat] then keep[#keep + 1] = cat end
    end
    if allowed then
        for _, cat in ipairs(change) do keep[#keep + 1] = cat end
    end
    if not commitLines(docLines({ categories = keep, types = wl.lists.types, excludeTypes = wl.lists.excludeTypes }), before) then
        return false, "file_write_failed"
    end
    X.emit("admin.whitelist", { field = "categories", targets = change, after = allowed, actor = actor })
    X.audit({ action = "whitelist", target = "categories", field = "category", before = tostring(not allowed),
        after = tostring(allowed), count = #change, admin = actor }, { targets = change })
    return true
end

-- Durability in whole percent, rounded down: the lowest of the body (getCondition /
-- getConditionMax, InventoryItem.java:2772, 2505) and, on an item with a head, the head
-- (getHeadCondition / getHeadConditionMax, :4792-4808) - an axe whose head reaches zero breaks
-- whatever the handle says (:4810-4824). A part whose maximum is not positive is skipped; an item
-- with no readable part is whole (100). Sharpness, uses and charge are not durability.
-- `pct >= minPct` is the same test as `current * 100 >= minPct * max` for every part.
function Codec.durabilityPct(item)
    local pct = 100
    local function part(cur, max)
        if type(cur) == "number" and type(max) == "number" and max > 0 then
            pct = math.min(pct, math.floor(math.max(0, cur) * 100 / max))
        end
    end
    part(call(item, "getCondition"), call(item, "getConditionMax"))
    if call(item, "hasHeadCondition") == true then part(call(item, "getHeadCondition"), call(item, "getHeadConditionMax")) end
    return pct
end

-- The system buys only what it could have handed out itself: the item must look like a freshly
-- created one of that type in everything the shop pays for (condition, uses, repairs, read
-- pages, how much of a food is left, fluid, no custom name, clothing wear). Age, modData, a
-- garment's look and a watch's alarm are not compared: vanilla writes the first two on ordinary
-- items (planks carry customName, Food.updateAge ticks age; Food.java:774) and rolls the other two
-- for every new copy. Of a food only the portion counts (owner decision 2026-10-02): eating scales
-- hunger, nutrition and thirst together (Food.multiplyFoodValues, Food.java:2265-2281), while
-- cooking, burning, freezing, thawing and warming only move flags, timers and the mood values
-- (Food.java:395-504, InventoryItem.java:2690-2706) - and the shop destroys what it buys, so none
-- of those is worth anything to it. A positive thirst (salty food) is zeroed by cooking
-- (Food.java:456-468), so only a quenching (negative) one is a portion.
local canonical = {}
local FOOD_PORTION = { "hunger", "calories", "proteins", "lipids", "carbs" }
local function canonicalCopy(s)
    local copy = {}
    -- a title and a schematic's recipes are rolled for every new copy, like a look, an alarm, the
    -- region of a plain map or the channels a radio has saved - and the one of them it is tuned
    -- to (DeviceData.setRandomChannel, Item.java:1780-1800), which is dropped below
    for k, v in pairs(s) do
        if k ~= "age" and k ~= "modData" and k ~= "look" and k ~= "alarm" and k ~= "label" and k ~= "title" and k ~= "recipes"
            and k ~= "mapId" and k ~= "presets" then
            copy[k] = v
        end
    end
    -- which part a new copy fits in a slot is rolled too (a skateboard's deck): each slot is compared
    -- without its part's type, so one missing its wheels or with a worn part is not new ("other")
    -- shortcut: each part's state is compared with the part the reference copy rolled for that slot,
    -- right while every part a slot takes has the same new state (the skateboard mod's do); compare
    -- each part with a new copy of its own type once a mod adds parts of one slot that differ there
    if type(s.parts) == "table" then
        local slots = {}
        for slot, ps in pairs(s.parts) do
            local part = type(ps) == "table" and canonicalCopy(ps) or {}
            part.type = nil
            slots[slot] = part
        end
        copy.parts = slots
    end
    if type(s.food) == "table" then
        local portion = {}
        for _, key in ipairs(FOOD_PORTION) do portion[key] = s.food[key] end
        if type(s.food.thirst) == "number" and s.food.thirst < 0 then portion.thirst = s.food.thirst end
        copy.food = portion
    end
    if type(s.device) == "table" then
        -- a hand-built set's readings go apart, so a refusal can name them (NOT_NEW "hand_built")
        local device, build = {}, nil
        for k, v in pairs(s.device) do
            if BUILD_KEY[k] then
                build = build or {}
                build[k] = v
            elseif k ~= "channel" then
                device[k] = v
            end
        end
        copy.device, copy.build = device, build
    end
    return copy
end

-- Why a copy is not new, in the order a refusal names it: the first field (in this order) that
-- differs from a fresh copy decides; a difference in anything else is "other".
local NOT_NEW = {
    { "dish", "prepared_dish" },
    { "food", "eaten" }, { "condition", "worn" }, { "head", "worn" }, { "sharpness", "worn" },
    { "uses", "used" }, { "keys", "used" }, { "repaired", "repaired" }, { "headRepaired", "repaired" },
    { "readPages", "read" }, { "name", "renamed" }, { "fluid", "fluid" }, { "cloth", "clothing_wear" },
    { "ammo", "weapon" }, { "clip", "weapon" }, { "chamber", "weapon" }, { "jammed", "weapon" },
    { "fireMode", "weapon" }, { "build", "hand_built" }, { "device", "device" }, { "light", "device" },
}
local function encoded(v) return v == nil and "" or EC.jsonEncode(v) end

-- true, or false and the reason (NOT_NEW's codes, "other" for anything else). `allowName` is a
-- SKU's own send name (ECShop): a copy carrying exactly that name is compared as if it carried the
-- fresh copy's own, so what the shop sold under that name comes back as new; any other name is
-- still "renamed". The reference stays cached per fullType, whatever name is allowed.
function Codec.isCanonical(item, fullType, ...)
    local allowName = ...
    if call(item, "getFullType") ~= fullType then return false, "other" end
    local ref = canonical[fullType]
    if not ref then
        local fresh = instanceItem(fullType)
        if not fresh then return false, "other" end
        local copy = canonicalCopy(Codec.snapshot(fresh))
        ref = { copy = copy, sig = Codec.signature(copy) }
        canonical[fullType] = ref
    end
    local copy = canonicalCopy(Codec.snapshot(item))
    if allowName ~= nil and copy.name == allowName then copy.name = ref.copy.name end
    if Codec.signature(copy) == ref.sig then return true end
    for _, pair in ipairs(NOT_NEW) do
        if encoded(copy[pair[1]]) ~= encoded(ref.copy[pair[1]]) then return false, pair[2] end
    end
    return false, "other"
end

-- A name given with setName alone (no setCustomName) is kept apart from a player's custom name
-- and rebuilt with setName only, in one of two fields (42.21 engine and vanilla Lua searched
-- 2026-10-09 / 2026-10-10):
--   s.title: one vanilla gave the item when it was made, a string nothing else on the item
--     derives - a script OnCreate (Item.java:1915-1918 -> InventoryItem.initialiseItem :4264-4271:
--     book, magazine, comic and newspaper titles, fliers, photos, postcards, lockets, ID badges,
--     dog tags, business cards, schematics, ItemCodeOnCreate.java), a literature item named by a
--     recipe or a story (newspapers and scratch tickets, RecipeCodeHelper.java:52, 241; RBTwiggy.java:44),
--     an owner's name on an ID, a dog tag or a monogram (InventoryItem.java:4976-4990). The
--     rebuild runs OnCreate again and rolls another, so the stored one is written back over it.
--   s.label: any other, another MOD's (Delirium Loot Box's boxes, DLB_Server.lua:342-349).
-- Neither is stored for a name that follows the item's state, which the rebuild gives it anew:
--   recorded media: setRecordedMediaIndex names a disc or tape after its content (:4178-4191)
--   food: dishes and evolved recipes (EvolvedRecipe.java:489, ISAddItemInRecipe.lua:75-215),
--     bowls, muffins, coffee (RecipeCodeOnCreate.java:71, 185-197, 349), foraged wild food
--     (forageSystem.lua:2270), the herbalist's berries (ISInventoryPane.lua:2101-2118), a fish's
--     size (fishing_properties.lua:709-765)
--   keys and key rings: the building, the car, the owner (ItemPickerJava.java:2366-2367,
--     BaseVehicle.java:10751, IsoGameCharacter.java:11489)
--   furniture and radios: the name comes from the sprite (Moveable.java:111-174) and
--     getDisplayName adds the switched-on prefix (:61-79)
-- Animals are never listed (EC.LISTING_FIXED_TYPES); a map is named by its script. Returns name,
-- given-by-vanilla.
local STATE_NAMED_TYPES = { "FOOD", "KEY", "KEY_RING", "MOVEABLE", "RADIO" }
local OWNER_TAGS = { "APPLY_OWNER_NAME", "MONOGRAM_OWNER_NAME" }
local function isType(script, n)
    local t = ItemType and ItemType[n]
    return t ~= nil and call(script, "isItemType", t) == true
end
local function hasTag(item, n)
    local t = ItemTag and ItemTag[n]
    return t ~= nil and call(item, "hasTag", t) == true
end
local function givenName(item)
    local script = call(item, "getScriptItem")
    if script == nil then return nil end
    local media = call(item, "getRecordedMediaIndex")
    if type(media) == "number" and media >= 0 then return nil end
    for _, n in ipairs(STATE_NAMED_TYPES) do
        if isType(script, n) then return nil end
    end
    if hasTag(item, "KEY_RING") then return nil end
    local name = call(item, "getDisplayName")
    if type(name) ~= "string" or name == "" or #name > Codec.LABEL_MAX then return nil end
    if name == call(script, "getDisplayName") then return nil end
    local vanilla = call(item, "getLuaCreate") ~= nil or isType(script, "LITERATURE")
    for _, n in ipairs(OWNER_TAGS) do vanilla = vanilla or hasTag(item, n) end
    return name, vanilla
end

-- Bounded snapshot; call after Codec.check passed. Food keeps its edible state and the world
-- hour it was listed at: escrow is not a freezer, so the rebuild ages it by the hours it spent
-- there (Codec.rebuild). Our own claim stamp is dropped on purpose.
function Codec.snapshot(item)
    local s = {
        type = call(item, "getFullType"),
        condition = call(item, "getCondition"),
        uses = call(item, "getCurrentUses"),
        age = call(item, "getAge"),
        repaired = call(item, "getHaveBeenRepaired"),
        readPages = call(item, "getAlreadyReadPages"),
    }
    if call(item, "isCustomName") == true then
        -- the raw name: getName() prefixes "Bloody, Worn" and the like, which a rebuild would
        -- then prefix a second time (InventoryItem.java:2428-2479, 3204-3206)
        local name = call(item, "getDisplayName")
        if type(name) == "string" and name ~= "" and #name <= Codec.MODDATA_STRING_MAX then s.name = name end
    else
        local name, vanilla = givenName(item)
        if vanilla then s.title = name else s.label = name end
    end
    s.recipes = ownRecipes(item) or nil
    if call(item, "getCategory") == "Food" then
        -- raw values: the plain getters add the burnt / stale / cooked modifiers, and writing those
        -- back would apply them a second time
        s.food = {
            hunger = call(item, "getHungChange"),
            thirst = call(item, "getThirstChangeUnmodified") or call(item, "getThirstChange"),
            cooked = call(item, "isCooked") == true,
            burnt = call(item, "isBurnt") == true,
            frozen = call(item, "isFrozen") == true,
            freezing = call(item, "getFreezingTime"),
            listedHours = worldHours(),
            calories = call(item, "getCalories"),
            proteins = call(item, "getProteins"),
            lipids = call(item, "getLipids"),
            carbs = call(item, "getCarbohydrates"),
            baseHunger = call(item, "getBaseHunger"),
            unhappy = call(item, "getUnhappyChangeUnmodified"),
            boredom = call(item, "getBoredomChangeUnmodified"),
            stress = call(item, "getStressChangeUnmodified"),
            endurance = call(item, "getEnduranceChangeUnmodified"),
            fatigue = call(item, "getFatigueChange"),
            pain = call(item, "getPainReduction"),
            flu = call(item, "getFluReduction"),
            cookingTime = call(item, "getCookingTime"),
            -- what the getter reads, which is not what is stored (restoreSickness)
            sickness = call(item, "getFoodSicknessChange"),
            -- a fresh copy has the script's shelf life; canning and cooked rice or pasta change it
            -- (RecipeCodeOnCooked.java:10-15, Food.java:450-453)
            offAge = call(item, "getOffAge"),
            offAgeMax = call(item, "getOffAgeMax"),
        }
        if call(item, "isCookedInMicrowave") == true then s.food.microwave = true end
        local chef = call(item, "getChef")
        if type(chef) == "string" and chef ~= "" and #chef <= Codec.MODDATA_STRING_MAX then s.food.chef = chef end
        -- the spices a recipe put in (EvolvedRecipe.java:538-544, 596-602): their effect is already in
        -- the values above, the list is what stops the same spice going in twice
        local spices = call(item, "getSpices")
        local n = spices and call(spices, "size") or 0
        if n > 0 then
            s.food.spices = {}
            for i = 0, math.min(n, Codec.SPICES_MAX) - 1 do s.food.spices[i + 1] = call(spices, "get", i) end
        end
        -- A dish (EvolvedRecipe.addItem, EvolvedRecipe.java:228-459): its values above already hold
        -- what the ingredients added; the list is what the game saves (InventoryItem.java save,
        -- extraItems), names the dish by and counts for the next ingredient. Raw meat in it makes it
        -- dangerous uncooked (:357-359), and the result takes the recipe's cookable flag (:257). The
        -- name ISAddItemInRecipe.checkName gives it is not a custom one, so it is kept apart from
        -- s.name: a rebuilt dish must still rename itself when the buyer adds to it.
        local extra = call(item, "getExtraItems")
        local k = extra and call(extra, "size") or 0
        if k > 0 then
            local dish = { items = {}, cookable = call(item, "isCookable") == true }
            for i = 0, math.min(k, Codec.SPICES_MAX) - 1 do dish.items[i + 1] = call(extra, "get", i) end
            if call(item, "isbDangerousUncooked") == true then dish.dangerous = true end
            local name = call(item, "getDisplayName")
            if s.name == nil and type(name) == "string" and name ~= "" and #name <= Codec.MODDATA_STRING_MAX then dish.name = name end
            s.dish = dish
        end
    end
    -- A fresh copy starts at the script's full head and edge: only a worn head, a dull edge or a
    -- repaired head is stored, so new copies keep one signature (and one listing).
    if call(item, "hasHeadCondition") == true then
        local head, max = call(item, "getHeadCondition"), call(item, "getHeadConditionMax")
        if type(head) == "number" and type(max) == "number" and head < max then s.head = head end
    end
    if call(item, "hasTimesHeadRepaired") == true then
        local repairs = call(item, "getTimesHeadRepaired")
        if type(repairs) == "number" and repairs > 0 then s.headRepaired = repairs end
    end
    if call(item, "hasSharpness") == true then
        local sharp, max = call(item, "getSharpness"), call(item, "getMaxSharpness")
        if type(sharp) == "number" and type(max) == "number" and sharp < max then s.sharpness = sharp end
    end
    -- rounds are a count on the gun or the magazine, and an inserted magazine is a flag: none of
    -- them is an item of its own
    local ammo = call(item, "getCurrentAmmoCount")
    if type(ammo) == "number" and ammo > 0 then s.ammo = ammo end
    if call(item, "isContainsClip") == true then s.clip = true end
    if call(item, "isRoundChambered") == true then s.chamber = true end
    if call(item, "isJammed") == true then s.jammed = true end
    local mode = call(item, "getFireMode")
    if type(mode) == "string" and mode ~= "" then s.fireMode = mode end
    if call(item, "isInfected") == true then s.infected = true end
    -- the parts it fitted itself travel inside it (carriedParts), each with its own state, by slot
    -- (one part per PartType, HandWeapon.java:1733-1748)
    local carried = carriedParts(item)
    if #carried > 0 then
        s.parts = {}
        for _, part in ipairs(carried) do
            local slot = call(part, "getPartType")
            if type(slot) == "string" and slot ~= "" then s.parts[slot] = Codec.snapshot(part) end
        end
    end
    local keyId = call(item, "getKeyId")
    if type(keyId) == "number" and keyId ~= -1 then s.keyId = keyId end
    local remoteId, remoteRange = call(item, "getRemoteControlID"), call(item, "getRemoteRange")
    if (type(remoteId) == "number" and remoteId ~= -1) or (type(remoteRange) == "number" and remoteRange ~= 0) then
        s.remote = { id = remoteId, range = remoteRange }
    end
    -- a padlock's key count: placing it hands that many keys out (Key.java:126-137 saves it,
    -- ISPadlockAction.lua:28); a plain key has none
    local keyCount = call(item, "getNumberOfKey")
    if type(keyCount) == "number" and keyCount ~= 0 then s.keys = keyCount end
    -- a bag's weight reduction is saved with it (InventoryContainer.java:57-60), and a MOD may raise it
    if call(item, "getInventory") ~= nil then
        local reduction = call(item, "getWeightReduction")
        if type(reduction) == "number" then s.reduction = reduction end
    end
    -- picked-up furniture without a script of its own is its sprite (freshOf; Moveable.save keeps it,
    -- Moveable.java:362-364), and a lamp keeps its battery, bulb and colour (:365-380, getters :289-360)
    local sprite = pieceSprite(item, s.type)
    if sprite and #sprite <= Codec.MODDATA_STRING_MAX then s.sprite = sprite end
    if call(item, "isLight") == true then
        local bulb = call(item, "getLightBulbItem")
        s.light = {
            battery = call(item, "isLightUseBattery") == true, hasBattery = call(item, "isLightHasBattery") == true,
            bulb = type(bulb) == "string" and #bulb <= Codec.MODDATA_STRING_MAX and bulb or nil,
            power = call(item, "getLightPower"), delta = call(item, "getLightDelta"),
            r = call(item, "getLightR"), g = call(item, "getLightG"), b = call(item, "getLightB"),
        }
    end
    -- radio / walkie-talkie: the tuned state lives in DeviceData (Radio.java:46; getters and the
    -- side-effect-free *Raw setters DeviceData.java:382-604, 1314-1326)
    local dev = call(item, "getDeviceData")
    if dev then
        s.device = {
            channel = call(dev, "getChannel"),
            power = call(dev, "getPower"),
            on = call(dev, "getIsTurnedOn") == true,
            volume = call(dev, "getDeviceVolume"),
            headphones = call(dev, "getHeadphoneType"),
            muted = call(dev, "getMicIsMuted") == true,
            battery = call(dev, "getHasBattery"),
            mediaType = call(dev, "getMediaType"),
            mediaIndex = call(dev, "getMediaIndex"),
        }
        -- a hand-built set's own readings, and the channels the device has saved: every new copy
        -- rolls its own list, so it is always stored and left out of the buyback comparison,
        -- like a watch's alarm
        buildReadings(dev, s.type, s.device)
        s.presets = savedChannels(item) or nil
    end
    -- a wristwatch: every new one rolls its alarm (AlarmClockClothing.randomizeAlarm), so it is
    -- always stored, and left out of the buyback comparison like a garment's look
    local hour = call(item, "getHour")
    if type(hour) == "number" then
        s.alarm = { hour = hour, minute = call(item, "getMinute"), set = call(item, "isAlarmSet") == true }
    end
    -- a map's region, when it is not its script's (ownMapId); stateCheck refuses one too long to keep
    local mapId = ownMapId(item)
    if mapId and #mapId <= Codec.MODDATA_STRING_MAX then s.mapId = mapId end
    clothSnapshot(item, s)
    local fluid = fluidOf(item)
    if fluid and fluid.name ~= "" and (fluid.amount or 0) > 0 then s.fluid = { name = fluid.name, amount = fluid.amount } end
    local md = call(item, "getModData")
    if type(md) == "table" then
        local copy, leaves = copyModData(md, 0, 0, nil)
        if copy and leaves > 0 then s.modData = copy end
    end
    return s
end

-- Hidden records two copies of one item may differ in without being different goods. A lot
-- leaves them out of the comparison (Codec.signature) and keeps one only when every copy carries
-- the same value (Codec.lotSnapshot), so merging can lose such a record but never hand it to a
-- copy that did not have it. Nothing reads either kind back (vanilla Lua, the engine and the
-- production server's mods, searched 2026-10-02):
--   MIC42_*: MinidoracatCleaner's "<last mover>,<hour>" and dropper stamps
--     (MinidoracatCleaner_Core.lua:21-34), rewritten whenever the item is moved or dropped
--   <Module.Type> = count: the inputs of a craft with a single output
--     (ISHandcraftAction:performRecipe, ISHandcraftAction.lua:240-251 in 42.22.2)
local function looseRecord(k, v)
    if type(k) ~= "string" then return false end
    if string.sub(k, 1, 6) == "MIC42_" then return true end
    return type(v) == "number" and string.find(k, ".", 1, true) ~= nil and itemExists(k)
end

-- Items with the same signature are interchangeable copies (one listing may carry several of
-- them): the whole snapshot except the clock it was taken at and the loose records above.
function Codec.signature(s)
    local copy = {}
    for k, v in pairs(s) do copy[k] = v end
    -- a hand-built set's drain and loudness are floats a recipe rolled: compared in full (Kahlua's
    -- number text keeps the whole double, KahluaUtil.java:180-189), where the encoder below
    -- writes six decimals and would call two sets a hair apart one
    local d = s.device
    if type(d) == "table" and (type(d.useDelta) == "number" or type(d.volumeRange) == "number") then
        local device = {}
        for k, v in pairs(d) do device[k] = v end
        if type(d.useDelta) == "number" then device.useDelta = tostring(d.useDelta) end
        if type(d.volumeRange) == "number" then device.volumeRange = tostring(d.volumeRange) end
        copy.device = device
    end
    local food = s.food
    if type(food) == "table" and food.listedHours ~= nil then
        local f = {}
        for k, v in pairs(food) do if k ~= "listedHours" then f[k] = v end end
        copy.food = f
    end
    if type(s.modData) == "table" then
        local md, any = {}, false
        for k, v in pairs(s.modData) do
            if not looseRecord(k, v) then
                md[k] = v
                any = true
            end
        end
        copy.modData = any and md or nil
    end
    return EC.jsonEncode(copy)
end

-- The one snapshot a lot is stored as, once every copy passed the same signature: the first
-- copy's, with a loose record kept only when all of them carry it with the same value.
function Codec.lotSnapshot(items)
    local s = Codec.snapshot(items[1])
    -- a unique item is its own lot (Codec.escrowUnique refuses two): nothing of it is merged
    if #items < 2 or type(s.modData) ~= "table" or Codec.uniqueTypes[s.type] then return s end
    local others = {}
    for i = 2, #items do others[#others + 1] = call(items[i], "getModData") end
    local md, any = {}, false
    for k, v in pairs(s.modData) do
        local keep = true
        if looseRecord(k, v) then
            for _, o in ipairs(others) do
                if type(o) ~= "table" or o[k] ~= v then
                    keep = false
                    break
                end
            end
        end
        if keep then
            md[k] = v
            any = true
        end
    end
    s.modData = any and md or nil
    return s
end

-- A food's relief against food sickness (lemongrass -12, ginger -1) is read through a getter that
-- divides it for a burnt (3), stale (1.3) or rotten (2.2) item and multiplies it for a cooked one
-- (1.3), truncating (Food.java:2079-2089), so writing the reading back would scale it twice. The
-- snapshot keeps the reading; the rebuild, in the state and at the age the item was listed in,
-- looks for the stored value that reads the same, nearest to the reading first (a third
-- truncates, so up to 3|reading| + 2 away). Any whole copy already reads the same.
local function restoreSickness(item, want, listedAge)
    if type(listedAge) == "number" then call(item, "setAge", listedAge) end
    if call(item, "getFoodSicknessChange") == want then return end
    local function reads(stored)
        call(item, "setFoodSicknessChange", stored)
        return call(item, "getFoodSicknessChange") == want
    end
    for d = 0, 3 * math.abs(want) + 2 do
        if reads(want - d) or reads(want + d) then return end
    end
    local script = call(item, "getScriptItem")
    call(item, "setFoodSicknessChange", script and call(script, "getFoodSicknessChange") or 0)
end

-- The item state of a snapshot on a fresh item; nil, err when its script or liquid is not here,
-- with true after it when the lookup failed and nobody knows (Codec.canRebuild).
-- A `fresh` snapshot ({ type, name, fresh = true }: a named shop row, ECShop.buy) is a new item
-- under that name and nothing else - none of the restores below runs, so the script's own state
-- (a full bottle's fluid, a new tool's condition) stays exactly as the engine made it.
local function rebuildState(s)
    if type(s) ~= "table" or type(s.type) ~= "string" then return nil, "invalid_snapshot" end
    local item, failed = freshOf(s)
    if not item then return nil, "item_unavailable", failed end
    if s.fresh == true then
        if type(s.name) == "string" then
            call(item, "setName", s.name)
            call(item, "setCustomName", true)
        end
        return item
    end
    -- the parts OnCreate just fitted come off, and exactly the snapshot's go on - none for one that
    -- names none (an ordinary weapon travels bare; a snapshot from before parts were carried): the
    -- same call the parts' own mod fits them with. A part whose script is gone, or that does not
    -- go on in its slot, leaves no item, so the letter waits instead of handing over an incomplete
    -- one. Detaching takes a part's clip size off the weapon and attaching never adds it
    -- (HandWeapon.java:1779-1828), so the new copy's clip size is put back.
    local clip = call(item, "getClipSize")
    for _, part in ipairs(fittedParts(item)) do call(item, "detachWeaponPart", part) end
    if type(clip) == "number" then call(item, "setClipSize", clip) end
    if type(s.parts) == "table" then
        for slot, ps in pairs(s.parts) do
            local part, perr, unsure = rebuildState(ps)
            if not part then return nil, perr, unsure end
            call(item, "attachWeaponPart", part, true)
            if call(item, "getWeaponPart", slot) ~= part then return nil, "item_unavailable" end
        end
    end
    if type(s.condition) == "number" then call(item, "setCondition", s.condition) end
    -- head before edge: the edge is capped by the head's share of its maximum
    if type(s.head) == "number" then call(item, "setHeadCondition", s.head) end
    if type(s.headRepaired) == "number" then call(item, "setTimesHeadRepaired", s.headRepaired) end
    if type(s.sharpness) == "number" then call(item, "setSharpness", s.sharpness) end
    if type(s.ammo) == "number" then call(item, "setCurrentAmmoCount", s.ammo) end
    if s.clip then call(item, "setContainsClip", true) end
    if s.chamber then call(item, "setRoundChambered", true) end
    if s.jammed then call(item, "setJammed", true) end
    if type(s.fireMode) == "string" then call(item, "setFireMode", s.fireMode) end
    if s.infected then call(item, "setInfected", true) end
    if type(s.keyId) == "number" then call(item, "setKeyId", s.keyId) end
    if type(s.remote) == "table" then
        if type(s.remote.id) == "number" then call(item, "setRemoteControlID", s.remote.id) end
        if type(s.remote.range) == "number" then call(item, "setRemoteRange", s.remote.range) end
    end
    -- On a food whose uses come from its hunger this eats the fresh copy down to the snapshot's uses
    -- (Food.java:2208-2219 -> consumeHunger -> multiplyFoodValues, :2264-2281, :2664-2667): every value
    -- that scales must be written back below, the relief included (restoreSickness).
    if type(s.uses) == "number" then call(item, "setCurrentUses", s.uses) end
    local age = s.age
    local food = s.food
    if type(food) == "table" then
        -- the hours in escrow count like hours on a shelf (Food.java:774: age += hours * rot speed / 24)
        local now = worldHours()
        if type(age) == "number" and type(food.listedHours) == "number" and now and now > food.listedHours then
            age = age + (now - food.listedHours) * rotSpeed() / 24
        end
        if type(food.hunger) == "number" then call(item, "setHungChange", food.hunger) end
        if type(food.thirst) == "number" then call(item, "setThirstChange", food.thirst) end
        if food.cooked then call(item, "setCooked", true) end
        if food.burnt then call(item, "setBurnt", true) end
        if type(food.freezing) == "number" then call(item, "setFreezingTime", food.freezing) end
        if food.frozen then call(item, "setFrozen", true) end
        if type(food.calories) == "number" then call(item, "setCalories", food.calories) end
        if type(food.proteins) == "number" then call(item, "setProteins", food.proteins) end
        if type(food.lipids) == "number" then call(item, "setLipids", food.lipids) end
        if type(food.carbs) == "number" then call(item, "setCarbohydrates", food.carbs) end
        if type(food.baseHunger) == "number" then call(item, "setBaseHunger", food.baseHunger) end
        if type(food.unhappy) == "number" then call(item, "setUnhappyChange", food.unhappy) end
        if type(food.boredom) == "number" then call(item, "setBoredomChange", food.boredom) end
        if type(food.stress) == "number" then call(item, "setStressChange", food.stress) end
        if type(food.endurance) == "number" then call(item, "setEnduranceChange", food.endurance) end
        if type(food.fatigue) == "number" then call(item, "setFatigueChange", food.fatigue) end
        if type(food.pain) == "number" then call(item, "setPainReduction", food.pain) end
        if type(food.flu) == "number" then call(item, "setFluReduction", food.flu) end
        if type(food.cookingTime) == "number" then call(item, "setCookingTime", food.cookingTime) end
        if food.microwave then call(item, "setCookedInMicrowave", true) end
        if type(food.chef) == "string" then call(item, "setChef", food.chef) end
        if type(food.offAge) == "number" then call(item, "setOffAge", food.offAge) end
        if type(food.offAgeMax) == "number" then call(item, "setOffAgeMax", food.offAgeMax) end
        if type(food.spices) == "table" and #food.spices > 0 then
            pcall(function()
                local list = ArrayList.new()
                for _, fullType in ipairs(food.spices) do list:add(fullType) end
                item:setSpices(list)
            end)
        end
        if type(food.sickness) == "number" then restoreSickness(item, food.sickness, s.age) end
    end
    if type(age) == "number" then call(item, "setAge", age) end
    if type(s.repaired) == "number" then call(item, "setHaveBeenRepaired", s.repaired) end
    if type(s.readPages) == "number" then call(item, "setAlreadyReadPages", s.readPages) end
    if type(s.cloth) == "table" or type(s.look) == "table" then clothRebuild(item, s) end
    local dish = s.dish
    if type(dish) == "table" then
        if type(dish.items) == "table" then
            for _, fullType in ipairs(dish.items) do call(item, "addExtraItem", fullType) end
        end
        if dish.dangerous then call(item, "setbDangerousUncooked", true) end
        if type(dish.cookable) == "boolean" then call(item, "setIsCookable", dish.cookable) end
        if type(dish.name) == "string" then call(item, "setName", dish.name) end
    end
    if type(s.name) == "string" then
        call(item, "setName", s.name)
        call(item, "setCustomName", true)
    end
    -- a name given with setName alone, not the player's: no custom flag (Codec.snapshot, givenName);
    -- a title goes over the one OnCreate just rolled for this copy
    if type(s.label) == "string" then call(item, "setName", s.label) end
    if type(s.title) == "string" then call(item, "setName", s.title) end
    if type(s.recipes) == "table" and ArrayList then
        local list = ArrayList.new()
        for _, r in ipairs(s.recipes) do list:add(r) end
        call(item, "setLearnedRecipes", list)
    end
    if type(s.device) == "table" then
        local dev = call(item, "getDeviceData")
        local d = s.device
        if dev then
            -- a hand-built set's own readings over the new copy's (DEVICE_BUILD: stored as the
            -- setter takes them); a snapshot from before they were kept has none and leaves the
            -- copy as it is
            for _, f in ipairs(DEVICE_BUILD) do
                local v = d[f[1]]
                if v ~= nil and v == v and type(v) == type(call(dev, f[2])) then call(dev, f[3], v) end
            end
            if type(d.channel) == "number" then call(dev, "setChannelRaw", d.channel) end
            if type(d.power) == "number" then call(dev, "setPower", d.power) end
            if type(d.volume) == "number" then call(dev, "setDeviceVolumeRaw", d.volume) end
            if type(d.headphones) == "number" then call(dev, "setHeadphoneType", d.headphones) end
            if type(d.battery) == "boolean" then call(dev, "setHasBattery", d.battery) end
            if d.muted then call(dev, "setMicIsMuted", true) end
            if type(d.mediaType) == "number" then call(dev, "setMediaType", d.mediaType) end
            -- no setMediaIndex: see device_media in Codec.stateCheck (a listed device holds no medium)
            if d.on then call(dev, "setTurnedOnRaw", true) end
        end
    end
    -- the channels it had saved go over the ones this copy just rolled, each added to the list the
    -- way the native panel adds one (RWMChannel.lua:88-108): a name or a frequency may repeat
    if type(s.presets) == "table" and PresetEntry then
        local dev = call(item, "getDeviceData")
        local presets = dev and call(dev, "getDevicePresets")
        local list = presets and call(presets, "getPresets")
        if list then
            -- room for all of them: a list longer than the copy's limit is cut when the item
            -- is next loaded (DevicePresets.java:130-142; another mod may have raised the limit)
            if #s.presets > (call(presets, "getMaxPresets") or 0) then call(presets, "setMaxPresets", #s.presets) end
            call(list, "clear")
            for _, p in ipairs(s.presets) do
                if type(p) == "table" and type(p.name) == "string" and type(p.freq) == "number" then
                    local ok, entry = pcall(PresetEntry.new, p.name, p.freq)
                    if ok and entry ~= nil then call(list, "add", entry) end
                end
            end
        end
    end
    if type(s.mapId) == "string" then call(item, "setMapID", s.mapId) end
    if type(s.keys) == "number" then call(item, "setNumberOfKey", s.keys) end
    if type(s.reduction) == "number" then call(item, "setWeightReduction", s.reduction) end
    if type(s.light) == "table" then
        local l = s.light
        call(item, "setLightUseBattery", l.battery == true)
        call(item, "setLightHasBattery", l.hasBattery == true)
        if type(l.bulb) == "string" then call(item, "setLightBulbItem", l.bulb) end
        for key, setter in pairs({ power = "setLightPower", delta = "setLightDelta", r = "setLightR", g = "setLightG", b = "setLightB" }) do
            if type(l[key]) == "number" then call(item, setter, l[key]) end
        end
    end
    -- a fresh container starts with its script's fluid (FluidContainer.readFromScript,
    -- FluidContainer.java:99-112) and an empty one leaves no fluid in the snapshot: empty it unless it
    -- already holds what it should, which then keeps its seal and its own colour.
    -- A liquid whose mod is gone, or that does not go in, leaves no item, as a missing part does.
    -- A bottle nobody opened and a locked input take nothing and raise nothing (canAddFluid, :898):
    -- one that held anything but the script's own fill had been opened, full or empty.
    local want = type(s.fluid) == "table" and (s.fluid.amount or 0) > 0 and s.fluid or nil
    local fc, fluid, unsure = call(item, "getFluidContainer"), nil, nil
    -- picked-up furniture (Moveable.getWorldSprite, Moveable.java:108; "" on a walkie-talkie) is made
    -- without the container its object had, a water dispenser for one: its liquid has never travelled
    local piece = not fc and call(item, "getWorldSprite")
    if type(piece) == "string" and piece ~= "" then want = nil end
    if want then
        fluid, unsure = EC.fluid(want.name)
        if fluid == nil or not fc then return nil, "item_unavailable", unsure end
    end
    local new = want and fluidOf(item)
    if fc and not (new and new.name == want.name and math.abs(new.amount - want.amount) < 0.0001
        and call(fc, "isMixture") ~= true) then
        call(fc, "Empty")
        if call(fc, "canPlayerEmpty") == false then call(fc, "setCanPlayerEmpty", true) end
        if fluid then
            local locked = call(fc, "isInputLocked") == true
            if locked then call(fc, "setInputLocked", false) end
            call(fc, "addFluid", fluid, want.amount)
            if locked then call(fc, "setInputLocked", true) end
            local got = call(fc, "getAmount")
            if got == nil or got <= 0 then return nil, "item_unavailable", got == nil end
        end
    end
    -- last: once it is on the clock stays in the engine's update list (Codec.canRebuild), refused or not
    if type(s.alarm) == "table" then
        if type(s.alarm.hour) == "number" then call(item, "setHour", s.alarm.hour) end
        if type(s.alarm.minute) == "number" then call(item, "setMinute", s.alarm.minute) end
        call(item, "setAlarmSet", s.alarm.set == true)
    end
    if type(s.modData) == "table" then
        local md = call(item, "getModData")
        if type(md) == "table" then
            local copy = copyModData(s.modData, 0, 0, nil)
            for k, v in pairs(copy or {}) do md[k] = v end
        end
    end
    return item
end

-- Can this snapshot be made here at all - its item, its liquid, the parts on it, the mod of a unique one -
-- without telling that mod anything? Asked where money is about to be held or paid for an item
-- nobody makes yet (ECAuction). true or false; nil when the attempt raised or nobody could be asked.
function Codec.canRebuild(s)
    local ok, item, err, failed = pcall(rebuildState, s)
    if not ok or failed then
        EC.log("snapshot check failed: " .. tostring(ok and err or item))
        return nil
    end
    if item == nil then return false end
    -- a set alarm keeps a clock in the engine's update list for good (AlarmClockClothing.java:212, 259)
    call(item, "setAlarmSet", false)
    local u = s.unique
    if u == nil then return true end
    local entry = Codec.uniqueTypes[s.type]
    return type(u) == "table" and entry ~= nil and entry.mod == u.mod
end

-- Fresh item from a snapshot, and the one door every handover goes through (ECMailbox build, for
-- a purchase, an auction win, every return, a claim, a redelivery and an admin restore alike).
-- A snapshot carrying s.unique is handed to its mod's rebuilt(ext, item, player, ctx) right here,
-- before anything reads the item's id or weight or puts it anywhere; ctx = { kind, ref, mail, to }
-- from the caller. A mod that is not registered, or whose rebuilt raises, leaves no item
-- (item_unavailable): the letter waits instead of handing over a capsule without its car. The
-- handler gets a copy of ext, so the stored snapshot never changes.
function Codec.rebuild(s, player, ctx)
    local item, err = rebuildState(s)
    local u = item and s.unique
    if not u then return item, err end
    local entry = Codec.uniqueTypes[s.type]
    if type(u) ~= "table" or entry == nil or entry.mod ~= u.mod then
        EC.log("unique item " .. s.type .. " has no registered handler: not rebuilt")
        return nil, "item_unavailable"
    end
    if not uniqueCall(entry, "rebuilt", jsonCopy(u.ext, math.huge), item, player, ctx or {}) then
        return nil, "item_unavailable"
    end
    return item
end

-- The escrow step of a listing or an auction - the last refusal before the items leave, after
-- every price, fee, limit and terminal check. Nothing for a lot of ordinary items. A unique item
-- (always alone: a second one is invalid_args) asks its handler's escrow(item, player, channel,
-- ref) for the payload, `ref` being the id the listing or auction gets; the payload is stored as
-- s.unique on `s`. Returns nil, or the refusal reply (unique_refused, with the item type and the
-- handler's detail). A payload that is too large or not JSON (UNIQUE_EXT_MAX, ext.view within
-- UNIQUE_VIEW_MAX) or that the recovery journal could not carry is refused after the handler
-- already answered, so its aborted(ext, player, ref) is told.
function Codec.escrowUnique(items, s, player, channel, ref)
    local entry = Codec.uniqueTypes[s.type]
    if entry == nil then return nil end
    if #items ~= 1 then return { ok = false, error = "invalid_args" } end
    local refusal = { ok = false, error = "unique_refused", item = s.type }
    local called, ext, detail = uniqueCall(entry, "escrow", items[1], player, channel, ref)
    if not called then return refusal end
    if ext == nil or ext == false then
        refusal.uniqueDetail = uniqueDetail(detail)
        return refusal
    end
    local copy = jsonCopy(ext, Codec.UNIQUE_EXT_MAX)
    local view = type(copy) == "table" and copy.view or nil
    if copy ~= nil and (view == nil or (type(view) == "table" and jsonCopy(view, Codec.UNIQUE_VIEW_MAX) ~= nil)) then
        s.unique = { mod = entry.mod, ext = copy }
        local J = S.RecoveryJournal
        if J == nil or J.packable == nil or J.packable(s) then return nil end
        s.unique = nil
    end
    EC.log("unique item " .. s.type .. ": the payload of " .. entry.mod .. " is too large, not JSON or not journalable")
    uniqueCall(entry, "aborted", ext, player, ref)
    return refusal
end

-- An intake whose escrow already answered did not happen after all (the recovery record, the
-- removal or the fee refused it): the handler's optional aborted(ext, player, ref).
function Codec.abortUnique(s, player, ref)
    local u = type(s) == "table" and s.unique or nil
    local entry = type(u) == "table" and Codec.uniqueTypes[s.type] or nil
    if entry then uniqueCall(entry, "aborted", jsonCopy(u.ext, math.huge), player, ref) end
end

local function uniqueExt(s)
    local u = type(s) == "table" and s.unique or nil
    local ext = type(u) == "table" and u.ext or nil
    return type(ext) == "table" and ext or nil
end

-- ext.view: what listing rows send the client as `row.view` (never ext itself or s.unique).
function Codec.uniqueView(s)
    local ext = uniqueExt(s)
    return ext and type(ext.view) == "table" and ext.view or nil
end

-- ext.weight: the real weight of a unique item with its contents, for the capacity estimates and
-- the mail-or-backpack decision. nil when the payload has none (the item's own weight then).
function Codec.uniqueWeight(s)
    local ext = uniqueExt(s)
    local w = ext and ext.weight
    if type(w) == "number" and w >= 0 and w < math.huge then return w end
    return nil
end

-- The snapshot of an item another mod carries itself (a capsule's cargo, MinidoracatEconomy.v1.
-- snapshotItem): the state check and the fixed classes (reason "fixed"), but no whitelist and no
-- blocked types; opts.contents = true lets a container with contents through (the caller carries
-- those). A map is "fixed" here too: the markers drawn on it would be dropped, and only the
-- trading pages warn the player about that. Returns the snapshot, or nil and the reason. Changes
-- nothing.
function Codec.snapshotItem(item, opts)
    if type(call(item, "getFullType")) ~= "string" then return nil, "invalid_item" end
    local script = call(item, "getScriptItem")
    if EC.isFixedType(script) or EC.isMapType(script) then return nil, "fixed" end
    local pass, reason = Codec.stateCheck(item, type(opts) == "table" and opts.contents == true)
    if not pass then return nil, reason end
    return Codec.snapshot(item)
end

-- ---------- buyer preview ----------
-- What a buyer sees of a snapshot before paying: filtered, never the snapshot itself. No modData
-- (owner decision 2026-09-28), no key or remote ids (flags only), no raw per-part bytes. Maxima come
-- from one fresh copy per fullType, the way isCanonical gets its reference.
local maxima = {}
local function maximaOf(s)
    local fullType = s.type
    local m = maxima[fullType]
    if m then return m end
    m = {}
    local fresh, failed = freshOf(s)
    if fresh then
        m.cond = call(fresh, "getConditionMax")
        if call(fresh, "hasHeadCondition") == true then m.head = call(fresh, "getHeadConditionMax") end
        m.sharp = call(fresh, "hasSharpness") == true
        m.uses = call(fresh, "getCurrentUses")
        m.ammo = call(fresh, "getMaxAmmo")
        m.offAge = call(fresh, "getOffAge")
        local fc = call(fresh, "getFluidContainer")
        if fc then m.fluidCap = call(fc, "getCapacity") end
        local dev = call(fresh, "getDeviceData")
        m.battery = dev ~= nil and call(dev, "getIsBatteryPowered") == true
        local script = call(fresh, "getScriptItem")
        m.base = script and call(script, "getDisplayName")
    end
    if not failed then maxima[fullType] = m end
    return m
end

local function num(v) if type(v) == "number" and v == v then return v end; return nil end
local function round(v, step) return math.floor(v / step + 0.5) * step end
local function bits(mask)
    local n = 0
    for i = 1, 32 do if hasBit(mask, i) then n = n + 1 end end
    return n
end

function Codec.preview(s)
    if type(s) ~= "table" or type(s.type) ~= "string" then return nil end
    local m = maximaOf(s)
    local p = { cond = num(s.condition), condMax = num(m.cond) }
    if num(m.head) then p.head, p.headMax = num(s.head) or m.head, m.head end
    if m.sharp then
        -- an unstored edge is at its maximum, which the head (or the body) caps (InventoryItem.java:4605-4611)
        local cap = 1
        if p.head and p.headMax and p.headMax > 0 then cap = p.head / p.headMax
        elseif p.cond and p.condMax and p.condMax > 0 then cap = p.cond / p.condMax end
        p.sharp = math.floor(math.min(num(s.sharpness) or 1, cap, 1) * 100 + 0.5)
    end
    -- a dish's portions grow with every ingredient, so a fresh copy's count is no maximum for it
    if num(s.uses) and (num(m.uses) or 0) > 1 and s.dish == nil then p.uses, p.usesMax = s.uses, m.uses end
    -- a battery device (the script's UsesBattery -> setIsBatteryPowered, Item.java:1789): whether
    -- the battery is in and how full it is (DeviceData.java:259-273, 588-601)
    local d = s.device
    if m.battery and type(d) == "table" then
        if d.battery == false then p.battery = false
        elseif num(d.power) then p.power = math.floor(math.max(0, math.min(1, d.power)) * 100 + 0.5) end
    end
    -- a hand-built set's own readings (DEVICE_BUILD; one it does not store is a new copy's): what
    -- the buyer pays for. The drain is a share of a new copy's.
    local base = type(d) == "table" and deviceBaseOf(s.type)
    if base then
        local own, any = {}, false
        for _, f in ipairs(DEVICE_BUILD) do
            own[f[1]] = base[f[1]]
            if d[f[1]] ~= nil then own[f[1]], any = d[f[1]], true end
        end
        if any then
            p.radio = { reach = num(own.transmitRange), bandMin = num(own.minChannel), bandMax = num(own.maxChannel),
                loud = num(own.volumeRange), highTier = own.highTier == true or nil }
            local drain, stock = num(own.useDelta), num(base.useDelta)
            if drain and stock and stock > 0 then p.radio.drain = math.floor(drain / stock * 100 + 0.5) end
        end
    end
    if (num(m.ammo) or 0) > 0 then p.ammo, p.ammoMax = num(s.ammo) or 0, m.ammo end
    if s.clip then p.clip = true end
    if s.chamber then p.chamber = true end
    if s.jammed then p.jammed = true end
    if type(s.fireMode) == "string" and string.match(s.fireMode, "^[%w_]+$") and #s.fireMode <= 32 then p.fireMode = s.fireMode end
    if (num(s.repaired) or 0) > 0 then p.repaired = s.repaired end
    if (num(s.headRepaired) or 0) > 0 then p.headRepaired = s.headRepaired end
    if s.infected then p.infected = true end
    if s.keyId ~= nil then p.keyed = true end
    if s.remote ~= nil then p.paired = true end
    if type(s.name) == "string" then p.name = s.name elseif type(s.label) == "string" then p.name = s.label end
    -- the client writes a title after the type's own name, so a leading "<type name>: " goes
    -- ("Badge: Alyson Doty" -> "Alyson Doty"); a title in any other shape stays whole
    if type(s.title) == "string" then
        local t, base = s.title, m.base
        if type(base) == "string" and base ~= "" and #t > #base + 2 and string.sub(t, 1, #base + 2) == base .. ": " then
            t = string.sub(t, #base + 3)
        end
        p.title = t
    end
    if type(s.dish) == "table" and type(s.dish.items) == "table" and #s.dish.items > 0 then p.ingredients = s.dish.items end
    -- the parts that come with it (a board with or without its wheels, which deck)
    if type(s.parts) == "table" then
        local list = {}
        for _, ps in pairs(s.parts) do
            if type(ps) == "table" and type(ps.type) == "string" then list[#list + 1] = ps.type end
        end
        EC.sortSafe(list, function(a, b) return a < b end)
        if #list > 0 then p.parts = list end
    end
    local food = s.food
    if type(food) == "table" then
        p.food = { cooked = food.cooked == true, burnt = food.burnt == true, frozen = food.frozen == true }
        -- freshness when it was listed; escrow keeps ageing it (Codec.rebuild), the client says so
        local age, off = num(s.age), num(food.offAge) or num(m.offAge)
        if age and off and off < 1000000 then
            if age < off then p.food.freshDays = round((off - age) / rotSpeed(), 0.1) else p.food.stale = true end
        end
    end
    if type(s.fluid) == "table" and type(s.fluid.name) == "string" then
        p.fluid = s.fluid.name
        p.fluidL = round(num(s.fluid.amount) or 0, 0.01)
        if num(m.fluidCap) then p.fluidCap = round(m.fluidCap, 0.01) end
    end
    local c = s.cloth
    if type(c) == "table" then
        p.holes = bits(c.holes)
        local n = 0
        for _ in string.gmatch(c.patches or "", "%d+:%d+:%d+") do n = n + 1 end
        p.patches = n
        p.blood = math.floor((num(c.bloodLv) or 0) + 0.5)
        p.dirt = math.floor((num(c.dirtLv) or 0) + 0.5)
        p.wet = math.floor((num(c.wet) or 0) + 0.5)
    end
    return p
end

-- The parts on `item` that `keep(part)` does not claim come off into `inv`; how many did, and
-- how many could not. AddItem answers another object holding the same id instead of adding
-- (ItemContainer.java:521-523): that part goes back on.
local function detachInto(item, inv, keep)
    local parts = call(item, "getAllWeaponParts")
    if not parts then return 0, 0 end
    local list = {}
    pcall(function()
        for i = 0, parts:size() - 1 do list[#list + 1] = parts:get(i) end
    end)
    local n, failed = 0, 0
    for _, part in ipairs(list) do
        if not keep(part) then
            local ok, added = pcall(function()
                item:detachWeaponPart(part)
                if inv:AddItem(part) ~= part then
                    item:attachWeaponPart(part)
                    return false
                end
                sendAddItemToContainer(inv, part)
                return true
            end)
            if ok and added then n = n + 1 else failed = failed + 1 end
        end
    end
    return n, failed
end

-- Weapon attachments go back to the seller as their own items (they are WeaponPart items,
-- WeaponPart.java:169-171); the weapon is listed bare. The parts of a type that fits its own
-- (carriedParts) stay on: they travel inside its snapshot. Returns how many were detached.
function Codec.detachParts(item, inv)
    if #carriedParts(item) > 0 then return 0 end
    return detachInto(item, inv, function() return false end)
end

-- An older copy of a transferred item is taken back: the parts its transfer moved with it
-- (`stays`, engine id -> type, ECRecovery R.travelledParts) go with it; any other part on it is
-- the holder's and comes off into `inv`. Returns how many came off, and how many could not.
function Codec.detachBack(item, inv, stays)
    return detachInto(item, inv, function(part)
        local id = call(part, "getID")
        return id ~= nil and stays[id] ~= nil and stays[id] == call(part, "getFullType")
    end)
end

-- A snapshot without the parts it names: what a restore with no record of this server's behind it
-- may hand back (the item a part's mod refits itself), never parts nobody vouched for - nor a new
-- item with whatever parts it is made with (`fresh` is the shop's own, rebuildState).
function Codec.withoutParts(snapshot)
    if type(snapshot) ~= "table" or (snapshot.parts == nil and snapshot.fresh == nil) then return snapshot end
    local copy = {}
    for k, v in pairs(snapshot) do
        if k ~= "parts" and k ~= "fresh" then copy[k] = v end
    end
    return copy
end

function Codec.init(root)
    local ok, err = Codec.load()
    EC.log("whitelist: " .. (ok and (tostring(wl.counts.categories) .. " categories, " .. tostring(wl.counts.types) .. " types") or ("error " .. EC.jsonEncode(err))))
end

S.Codec = Codec

-- Revs 5 and 6 of the facade (ECIntegration header). Every module that raises the revision keeps
-- the higher number, so the load order between this file and ECEntitlements / ECTransfer is free.
local G = EC.Integration
if G and EC.v1 then
    G.API_REVISION = math.max(G.API_REVISION, 6)
    EC.v1.API_REVISION = G.API_REVISION
    EC.v1.CAPABILITIES.blockItemType = true
    EC.v1.CAPABILITIES.uniqueItemTypes = true
    EC.v1.blockItemType = Codec.blockItemType
    EC.v1.registerUniqueItemType = Codec.registerUniqueItemType
    EC.v1.snapshotItem = Codec.snapshotItem
    EC.v1.rebuildItem = function(s)
        local ok, item, err = pcall(Codec.rebuild, s)
        if not ok then return nil, "invalid_snapshot" end
        return item, err
    end
    EC.v1.detachParts = Codec.detachParts
end
S.onInit(Codec.init)
return Codec
