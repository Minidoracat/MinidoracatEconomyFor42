--[[
source-caps.json (ECIntegration): the daily mint caps in a file the host can edit, run by
scripts/smoke_harness.lua. The harness passes its fake PZ globals, clock and `check`; the file, the
ledger, the audit, the watcher and every reply go through the real modules. Every check counts
toward the harness EXPECTED_ASSERTIONS.

Each SC check is one thing a server owner relies on: which cap is in force, what the file says, what
a consumer mod can then pay out, and what the audit shows.
]]

local ctx = ...
local check, fire, fakePlayer = ctx.check, ctx.fire, ctx.fakePlayer
local EC = MinidoracatEconomy
local S, G, X, L, V = EC.Server, EC.Integration, EC.Export, EC.Ledger, EC.v1
local FILE, PENDING = G.CAPS_FILE, G.CAPS_FILE .. ".pending.json"
local QUEST, CLEANER, NEW = "ScQuest", "ScCleaner", "ScNew"

local function sources() return S.modData().config.sources end
local function cap(modId) return (sources()[modId] or {}).dailyMintCap end
local function text() local f = ctx.files()[FILE]; return f and table.concat(f.lines, "\n") end
local function put(...) ctx.files()[FILE] = { lines = { ... }, opens = 0 } end
local function caps(body) put('{"dailyMintCap":{' .. body .. '}}') end
local function tick(ms) ctx.setNow(ctx.now() + ms); fire("OnTickEvenPaused") end
local function settle() tick(S.WATCH_MS); tick(S.WATCH_SETTLE_MS) end
local function audits()
    local out = {}
    for _, e in ipairs(X.auditEntries(500)) do if e.action == "source" then out[#out + 1] = e end end
    return out          -- newest first
end
local function register(modId)
    return (V.registerSource({ modId = modId, displayName = { EN = modId }, currencies = { "survivor" }, reasonCodes = { "pay" } }))
end
local boss, reader = fakePlayer("sc-boss"), fakePlayer("sc-reader")
boss.role, reader.role = "admin", "moderator"
local serial = 0
local function ask(who, command, args)
    serial = serial + 1
    ctx.setNow(ctx.now() + 700)
    args.requestId = "sc-" .. serial
    ctx.clearSent()                 -- only the answer to this question counts
    fire("OnClientCommand", EC.COMMAND_MODULE, command, who, args)
    local sent = ctx.sent()
    for i = #sent, 1, -1 do if sent[i].command == command then return sent[i].args end end
end
local function set(args, blind)
    args.action, args.reason = "set", "sc test"
    local cfg = not blind and sources()[args.modId]
    if cfg and args.mintWas == nil and args.burnWas == nil then     -- a dialog just opened
        args.mintWas, args.burnWas = cfg.dailyMintCap or 0, cfg.dailyBurnCap or false
    end
    return ask(boss, "admin.sources", args)
end
local function world()              -- a fresh world and an empty folder
    ctx.store()[EC.MODDATA_KEY] = nil
    ctx.clearFiles(); ctx.clearSent()
    ctx.setNow(ctx.now() + 61000)
    ctx.setOnline({ boss, reader })
    fire("OnServerStarted")
end
-- the file as the server writes it: valid JSON, one row per line, sorted, every known source named.
-- Returns this scenario's own rows as "id=cap ..." (earlier scenarios left other sources registered).
local function written()
    local t = text() or ""
    local doc, own, last, named = EC.jsonDecode(t), {}, "", {}
    for id, value in string.gmatch(t, '\n    "([^"]+)": (%d+)') do
        if id <= last then return "unsorted" end
        last, named[id] = id, true
        if string.sub(id, 1, 2) == "Sc" then own[#own + 1] = id .. "=" .. value end
        if tonumber(value) ~= doc.dailyMintCap[id] then return "not the JSON" end
    end
    for id in pairs(sources()) do if not named[id] then return "missing " .. id end end
    return table.concat(own, " ")
end

-- ---------- the first file ----------

world()
local quest = register(QUEST)
register(CLEANER)
G.setSource(QUEST, { dailyMintCap = 5000 }, "sc", "fixture")
sources().ScGone = { dailyMintCap = 70, dailyBurnCap = 9, enabled = false }     -- a mod no longer loaded
ctx.files()[FILE] = nil
local before = #audits()
fire("OnServerStarted")
check(cap(QUEST) == 5000 and cap(CLEANER) == 0 and cap("ScGone") == 70 and #audits() == before
    and written() == "ScCleaner=0 ScGone=70 ScQuest=5000",
    "SC-1: a start without the file writes every known source's current cap, a mod no longer loaded included; no cap moves and nothing is audited")

-- ---------- a hand edit ----------

caps('"ScQuest":5000,"ScCleaner":1000')
before = #audits()
tick(S.WATCH_MS)
local early = cap(CLEANER)
tick(S.WATCH_SETTLE_MS)
local lines = audits()
check(early == 0 and cap(CLEANER) == 1000 and cap(QUEST) == 5000 and cap("ScGone") == 70 and #lines == before + 1
    and lines[1].target == CLEANER and lines[1].field == "dailyMintCap" and lines[1].before == 0 and lines[1].after == 1000
    and lines[1].admin == "source-caps.json" and text() == '{"dailyMintCap":{"ScQuest":5000,"ScCleaner":1000}}',
    "SC-2: an edited cap is in force after the look and the settle; one audit line names the file, a source left out keeps its cap, and the owner's text is not rewritten")

local emitted, realEmit = {}, X.emit
X.emit = function(kind, e, ...) emitted[#emitted + 1] = { kind = kind, e = e }; return realEmit(kind, e, ...) end
caps('"ScQuest":5000,"ScCleaner":80')
settle()
X.emit = realEmit
check(#emitted == 1 and emitted[1].kind == "admin.source" and emitted[1].e.sourceMod == CLEANER
    and emitted[1].e.after == 80 and emitted[1].e.actor == "source-caps.json",
    "SC-3: the event file gets one admin.source line for the one cap that changed, named after the file")

-- ---------- what a consumer can pay out ----------

local cleaner = register(CLEANER)
local n = 0
local function pay(src, amount)
    n = n + 1
    tick(100)
    local r = src.credit("sc-joe", "survivor", amount, { requestId = "sc-pay-" .. n, reasonCode = "pay" })
    return r.ok == true and "ok" or r.error
end
local paid = { pay(cleaner, 80), pay(cleaner, 1) }
caps('"ScCleaner":50'); settle()
paid[3] = pay(cleaner, 1)
caps('"ScCleaner":100'); settle()
paid[4], paid[5] = pay(cleaner, 21), pay(cleaner, 20)
caps('"ScCleaner":0'); settle()
paid[6] = pay(cleaner, 1)
caps('"ScCleaner":1000000000'); settle()
paid[7] = pay(cleaner, 5)
check(table.concat(paid, " ") == "ok cap_exceeded cap_exceeded cap_exceeded ok cap_exceeded ok"
    and L.getBalance("sc-joe", "survivor").available == 105 and cap(CLEANER) == G.CAP_MAX,
    "SC-4: payouts follow the file at once and count what today already paid: 80 of 80, nothing at 50, 20 more at 100, nothing at 0, on again at the maximum")

-- ---------- a file the server refuses ----------

caps('"ScQuest":5000,"ScCleaner":10'); settle()
local BAD = {
    { "a cap that is not a whole number beside a good one", 'range', '{"dailyMintCap":{"ScQuest":7,"ScCleaner":1.5}}' },
    { "a cap in quotes", 'range', '{"dailyMintCap":{"ScQuest":7,"ScCleaner":"1000"}}' },
    { "a negative cap", 'range', '{"dailyMintCap":{"ScQuest":7,"ScCleaner":-1}}' },
    { "a cap over the maximum", 'range', '{"dailyMintCap":{"ScQuest":7,"ScCleaner":1000000001}}' },
    { "an exponent", 'range', '{"dailyMintCap":{"ScQuest":7,"ScCleaner":1e3}}' },
    { "a leading zero", 'range', '{"dailyMintCap":{"ScQuest":7,"ScCleaner":0100}}' },
    { "null", 'range', '{"dailyMintCap":{"ScQuest":7,"ScCleaner":null}}' },
    { "a mod id with a space", 'bad_id', '{"dailyMintCap":{"ScQuest":7,"Sc Cleaner":5}}', "Sc Cleaner" },
    { "a mod id over 64 characters", 'bad_id', '{"dailyMintCap":{"ScQuest":7,"' .. string.rep("x", 65) .. '":5}}' },
    { "an empty mod id", 'bad_id', '{"dailyMintCap":{"ScQuest":7,"":5}}' },
    { "the same mod twice", 'duplicate_key', '{"dailyMintCap":{"ScQuest":7,"ScQuest":8}}', "ScQuest" },
    { "a missing comma", 'json', '{"dailyMintCap":{"ScQuest":7 "ScCleaner":5}}' },
    { "a comma after the last cap", 'json', '{"dailyMintCap":{"ScQuest":7,}}' },
    { "a missing bracket", 'json', '{"dailyMintCap":{"ScQuest":7}' },
    { "text after the end", 'json', '{"dailyMintCap":{"ScQuest":7}} x' },
    { "another setting", 'json', '{"dailyMintCap":{"ScQuest":7},"dailyBurnCap":{"ScQuest":1}}' },
    { "the setting twice", 'json', '{"dailyMintCap":{"ScQuest":7},"dailyMintCap":{"ScQuest":8}}' },
    { "a form feed, no white space in JSON", 'json', '{"dailyMintCap":{"ScQuest":7,\012"ScCleaner":5}}' },
    { "a vertical tab after a cap", 'json', '{"dailyMintCap":{"ScQuest":7\011}}' },
    { "a list", 'not_object', '{"dailyMintCap":[]}' },
    { "null instead of the caps", 'not_object', '{"dailyMintCap":null}' },
    { "an empty object", 'not_object', '{}' },
    { "an empty file", 'not_object', '' },
}
local wrong = {}
for _, b in ipairs(BAD) do
    local was = #audits()
    put(b[3]); settle(); settle()
    local e, st = audits()[1], G.capsStatus()
    if cap(QUEST) ~= 5000 or cap(CLEANER) ~= 10 or #audits() ~= was + 1 or e.field ~= "reload" or e.ok ~= false
        or e.errorCode ~= "source_caps_invalid" or e.errorDetail.code ~= b[2] or st.errorDetail.code ~= b[2]
        or b[4] and st.errorDetail.field ~= b[4]
        or text() ~= b[3] then
        wrong[#wrong + 1] = b[1] .. " (" .. tostring(st.errorDetail and st.errorDetail.code) .. ")"
    end
end
check(#wrong == 0, "SC-5: a file with anything wrong is refused whole, audited once and left as the owner wrote it; no cap moves (" .. table.concat(wrong, ", ") .. ")")

local crowd = {}
for i = 1, G.CAPS_ROWS_MAX do crowd[i] = '"ScCrowd' .. i .. '":1' end
caps(table.concat(crowd, ",") .. ',"ScQuest":7'); settle()
local tooMany = cap(QUEST) == 5000 and G.capsStatus().errorDetail.code == "too_many"
caps(table.concat(crowd, ",")); settle()
local packed = text()
local over = set({ modId = CLEANER, dailyMintCap = 11, dailyBurnCap = 44 })     -- with the known sources it leaves out
tooMany = tooMany and G.capsStatus().errorCode == nil and over.error == "file_write_failed" and text() == packed
    and cap(CLEANER) == 10 and sources()[CLEANER].dailyBurnCap ~= 44
local room = G.CAPS_ROWS_MAX
for _ in pairs(sources()) do room = room - 1 end
caps(table.concat(crowd, ",", 1, room)); settle()
local full = set({ modId = CLEANER, dailyMintCap = 11 })
fire("OnServerStarted"); settle()
local again = set({ modId = CLEANER, dailyMintCap = 12 })
check(tooMany and full.ok == true and again.ok == true and cap(CLEANER) == 12 and G.capsStatus().errorCode == nil
    and select(2, string.gsub(text(), '"ScCrowd%d+": 1[,\n]', "")) == room,
    "SC-5b: a file holds the same number of rows read or written, so what the panel saved is taken in by the next start; past it nothing is written or changed")
caps('"ScQuest":5000,"ScCleaner":10'); settle()

put("{", '  "dailyMintCap": {', '    "ScQuest": 7,', '    "ScCleaner" 5', "  }", "}"); settle()
local d = G.capsStatus().errorDetail
check(d.code == "json" and d.line == 4, "SC-6: a refusal names the line the file breaks at (" .. tostring(d.line) .. ")")

-- while a refused file lies there the panel neither overwrites it nor changes a cap
local broken = text()
local refused = set({ modId = QUEST, dailyMintCap = 6000, dailyBurnCap = 44, enabled = false })
local rest = set({ modId = QUEST, dailyBurnCap = 44 })
check(refused.ok == false and refused.error == "source_caps_stale" and cap(QUEST) == 5000 and sources()[QUEST].enabled ~= false
    and rest.ok == true and sources()[QUEST].dailyBurnCap == 44 and text() == broken,
    "SC-7: with a refused file the panel's cap change is refused as a whole and the file stays; the other settings can still be changed")
set({ modId = QUEST, dailyBurnCap = false })

local good = {
    { "the byte order mark some editors add", '\239\187\191{"dailyMintCap":{"ScQuest":5001}}', 5001 },
    { "Windows line ends", '{\r\n"dailyMintCap" : {\r\n"ScQuest" : 5002\r\n}\r\n}\r\n', 5002 },
    { "no caps at all", '{"dailyMintCap":{}}', 5002 },
}
wrong = {}
for _, g in ipairs(good) do
    put(g[2]); settle()
    if cap(QUEST) ~= g[3] or G.capsStatus().errorCode ~= nil then wrong[#wrong + 1] = g[1] end
end
check(#wrong == 0, "SC-8: a corrected file clears the error; a byte order mark, Windows line ends and an empty list are fine, and an empty list resets nothing (" .. table.concat(wrong, ", ") .. ")")

-- ---------- a file that cannot be read for a while ----------

caps('"ScQuest":5000,"ScCleaner":10'); settle()
before = #audits()
local realReader = getFileReader
getFileReader = function(path, ...) if path == FILE then return nil end return realReader(path, ...) end
tick(S.WATCH_MS)
local blind, held = G.capsStatus(), set({ modId = QUEST, dailyMintCap = 6000 })
getFileReader = realReader
settle()
check(blind.errorCode == "source_caps_invalid" and blind.errorDetail.code == "unavailable" and held.error == "source_caps_stale"
    and cap(QUEST) == 5000 and G.capsStatus().errorCode == nil and #audits() == before,
    "SC-9: a file that cannot be read shows as an error and holds the panel's cap changes; readable again as it was, the error clears without an audit line")

ctx.files()[PENDING] = { lines = { "previous-lines=1", text() }, opens = 0 }
ctx.files()[FILE] = nil
sources()[QUEST].dailyMintCap = 4000
fire("OnServerStarted")
local start = text() == nil and cap(QUEST) == 4000 and (G.capsStatus().errorDetail or {}).code == "unavailable"
caps('"ScQuest":1'); settle(); fire("OnServerStarted")
check(start and cap(QUEST) == 4000 and (G.capsStatus().errorDetail or {}).code == "unavailable",
    "SC-10: with an unconfirmed write on record neither a missing file nor the one there is believed: nothing is written and the world's caps stay")
ctx.files()[FILE] = nil
ctx.files()[PENDING] = nil
sources()[QUEST].dailyMintCap = 5000

-- ---------- the panel ----------

fire("OnServerStarted")
local saved = set({ modId = CLEANER, dailyMintCap = 300 })
before = #audits()
settle()
check(saved.ok == true and cap(CLEANER) == 300
    and written() == "ScCleaner=300 ScGone=70 ScQuest=5000" and #audits() == before and audits()[1].admin == "sc-boss",
    "SC-11: a cap saved in the panel is written to the file with every other source, sorted, one per line; the next look does not take it in again")

local opened = ctx.files()[FILE].opens
local same = set({ modId = CLEANER, dailyMintCap = 300, dailyBurnCap = 12 })
check(same.ok == true and sources()[CLEANER].dailyBurnCap == 12 and ctx.files()[FILE].opens == opened,
    "SC-12: saving another setting, or the cap it already has, does not write the file")

caps('"ScQuest":5000,"ScCleaner":900')        -- edited, not looked at yet
local late = set({ modId = CLEANER, dailyMintCap = 301 })
local kept = cap(CLEANER) == 300 and text() == '{"dailyMintCap":{"ScQuest":5000,"ScCleaner":900}}'
settle()
local landed = false                            -- the owner saves between the check and the write
getFileReader = function(path, ...)
    local r = realReader(path, ...)
    if path == FILE and not landed then landed = true; caps('"ScQuest":5000,"ScCleaner":899') end
    return r
end
local raced = set({ modId = CLEANER, dailyMintCap = 302 })
getFileReader = realReader
local survived = landed and raced.ok == false and cap(CLEANER) == 900 and text() == '{"dailyMintCap":{"ScQuest":5000,"ScCleaner":899}}'
settle()
survived = survived and cap(CLEANER) == 899
caps('"ScQuest":5000,"ScCleaner":900'); settle()
check(late.error == "source_caps_stale" and kept and survived and cap(CLEANER) == 900,
    "SC-13: a panel change that meets an edit the server has not taken in is refused, also one saved just before the write; the edit survives and applies")

local realWriter = getFileWriter
getFileWriter = function(path, ...) if path == FILE then return nil end return realWriter(path, ...) end
local failed = set({ modId = CLEANER, dailyMintCap = 400, dailyBurnCap = 99, enabled = false })
getFileWriter = realWriter
check(failed.error == "file_write_failed" and cap(CLEANER) == 900 and sources()[CLEANER].dailyBurnCap == 12
    and sources()[CLEANER].enabled ~= false and text() == '{"dailyMintCap":{"ScQuest":5000,"ScCleaner":900}}',
    "SC-14: a cap that could not be written changes nothing, neither the cap nor what was sent with it")

-- the text is in place and only the last look at the guard file goes wrong: once, then for longer
local function blindGuard(mint, times)
    getFileReader = function(path, ...)
        if path == PENDING and times > 0 and string.find(text(), '"ScCleaner": ' .. mint, 1, true) and #ctx.files()[PENDING].lines == 0 then
            times = times - 1
            return nil
        end
        return realReader(path, ...)
    end
end
before = #audits()
blindGuard(400, 1)
local kept1 = set({ modId = CLEANER, dailyMintCap = 400, dailyBurnCap = 99 })
local by = audits()[1].admin
settle()
local whole = kept1.ok == true and cap(CLEANER) == 400 and sources()[CLEANER].dailyBurnCap == 99 and by == "sc-boss" and #audits() == before + 2
blindGuard(401, 1000)
local unsure = set({ modId = CLEANER, dailyMintCap = 401, dailyBurnCap = 98 })
settle()
local still = cap(CLEANER) == 400 and sources()[CLEANER].dailyBurnCap == 99 and G.capsStatus().errorDetail.code == "unavailable"
getFileReader = realReader
settle()
local row = audits()[1]
check(whole and unsure.error == "source_caps_unsure" and still and cap(CLEANER) == 401 and sources()[CLEANER].dailyBurnCap == 99
    and row.after == 401 and row.admin == "sc-boss" and row.reason == "sc test" and G.capsStatus().errorCode == nil,
    "SC-14b: a save whose last look fails once is a save; one nobody can confirm says so and moves nothing, and if it turns up later the cap comes into force under the administrator who set it")
blindGuard(402, 1000)
set({ modId = CLEANER, dailyMintCap = 402 })
getFileReader = realReader
caps('"ScQuest":5000,"ScCleaner":403'); settle()
check(cap(CLEANER) == 403 and audits()[1].admin == G.CAPS_ACTOR, "SC-14d: another text found in its place is the owner's")
blindGuard(404, 1000)
set({ modId = CLEANER, dailyMintCap = 404 })
getFileReader = realReader
local backup = ctx.files()[FILE].lines
caps('"ScQuest":5000,"ScCleaner":403'); settle()        -- the owner puts the old one back, and later the copy
ctx.files()[FILE] = { lines = backup, opens = 0 }; settle()
check(cap(CLEANER) == 404 and audits()[1].admin == G.CAPS_ACTOR and audits()[1].reason == nil,
    "SC-14e: once the file was seen as something else, that text coming back is the owner's, not the administrator's")
caps('"ScQuest":5000,"ScCleaner":900'); settle()

-- the dialog was opened on caps that have changed since
local seenAt = { modId = CLEANER, dailyMintCap = 0, dailyBurnCap = 5, mintWas = 0, burnWas = 99 }
before = #audits()
local moved = set(seenAt)
local shown
for _, src in ipairs(moved.sources) do if src.modId == CLEANER then shown = src.dailyMintCap end end
local untouched = cap(CLEANER) == 900 and sources()[CLEANER].dailyBurnCap == 99 and #audits() == before
seenAt.mintWas, seenAt.burnWas = 900, 1
untouched = untouched and set(seenAt).error == "source_changed" and cap(CLEANER) == 900
seenAt.burnWas = 99
local now = set(seenAt)
local cleared = cap(CLEANER) == 0 and sources()[CLEANER].dailyBurnCap == 5
local unlimited = set({ modId = CLEANER, dailyMintCap = 900, dailyBurnCap = false, mintWas = 0, burnWas = 5 }).ok
    and set({ modId = CLEANER, dailyMintCap = 900, dailyBurnCap = 12, mintWas = 900, burnWas = false }).ok
local notSeen = 0
for _, a in ipairs({ { dailyMintCap = 1 }, { dailyBurnCap = 1 }, { dailyMintCap = 1, dailyBurnCap = 1, burnWas = 12 }, { dailyMintCap = 1, dailyBurnCap = 1, mintWas = 900 } }) do
    a.modId = CLEANER
    if set(a, true).error == "invalid_args" then notSeen = notSeen + 1 end
end
unlimited = unlimited and notSeen == 4 and cap(CLEANER) == 900 and sources()[CLEANER].dailyBurnCap == 12
check(moved.ok == false and moved.error == "source_changed" and shown == 900 and untouched and now.ok == true and cleared and unlimited,
    "SC-14c: caps that changed after the dialog opened are not written over, nor is taking them back reported as saved: refused whole with the caps in force, and accepted once those were seen; a cap sent without the one it replaces is refused too")

local denied = ask(reader, "admin.sources", { action = "set", modId = CLEANER, dailyMintCap = 1, reason = "x" })
local named = denied.requestId == "sc-" .. serial
named = ask(reader, "admin.sources", { action = "list" }).requestId == "sc-" .. serial and named
check(denied.error == "forbidden" and named and cap(CLEANER) == 900,
    "SC-15: a read-only role cannot change a cap; a refusal and a list name the request they answer")

ctx.files()[FILE] = nil                        -- the owner deleted it while the server runs
settle()
local gone = text() == nil and cap(CLEANER) == 900 and G.capsStatus().errorCode == nil
put("{"); settle()
gone = gone and G.capsStatus().errorCode ~= nil
ctx.files()[FILE] = nil; settle()               -- a broken one deleted
gone = gone and G.capsStatus().errorCode == nil
getFileReader = function(path, ...) if path == FILE then return nil end return realReader(path, ...) end
put("{"); settle()
gone = gone and G.capsStatus().errorDetail.code == "unavailable"
getFileReader = realReader
ctx.files()[FILE] = nil; settle()               -- one that could not be read deleted
gone = gone and G.capsStatus().errorCode == nil
caps('"ScQuest":5000,"ScCleaner":900,"ScEarly":7'); settle()
ctx.files()[FILE] = nil; settle()               -- ScEarly was only ever promised by this file
local back = set({ modId = CLEANER, dailyMintCap = 901 })
gone = gone and written() == "ScCleaner=901 ScGone=70 ScQuest=5000"
register("ScEarly")
check(gone and back.ok == true and cap("ScEarly") == 0,
    "SC-16: deleting the file while the server runs changes no cap and clears its error; the next cap changed in the panel writes it whole again, without what only the deleted file promised")
sources().ScEarly = nil

-- ---------- a mod named before it ever registered ----------

caps('"ScQuest":5000,"ScCleaner":901,"ScNew":250,"ScLater":5'); settle()
local unknown = sources()[NEW] == nil and G.capsStatus().errorCode == nil
set({ modId = CLEANER, dailyMintCap = 902 })
local carried = written() == "ScCleaner=902 ScGone=70 ScLater=5 ScNew=250 ScQuest=5000"
opened = ctx.files()[FILE].opens
before = #audits()
local fresh = register(NEW)
local first = audits()[1]
local once = #audits() == before + 1 and first.target == NEW and first.after == 250 and first.admin == "source-caps.json"
check(unknown and carried and once and cap(NEW) == 250 and pay(fresh, 250) == "ok" and pay(fresh, 1) == "cap_exceeded"
    and ctx.files()[FILE].opens == opened,
    "SC-17: a mod the file names before it registers keeps its row through a panel save and gets the cap, audited, the moment it registers")

G.setSource(NEW, { dailyMintCap = 260 }, "sc", "fixture")
register(NEW)
caps('"ScQuest":5000'); settle()                -- ScLater withdrawn before it ever registered
register("ScLater")
check(cap(NEW) == 260 and cap("ScLater") == 0,
    "SC-18: registering again does not bring an older cap back, and a row removed before its mod registered grants nothing")

-- ---------- a restart ----------

caps('"ScQuest":5000,"ScCleaner":1000,"ScGhost":9'); settle()
before = #audits()
fire("OnServerStarted")
local quiet = #audits() == before and cap(CLEANER) == 1000
sources()[CLEANER].dailyMintCap = 3             -- the world was rolled back to an older save
fire("OnServerStarted")
lines = audits()
check(quiet and cap(CLEANER) == 1000 and #lines == before + 1 and lines[1].before == 3 and lines[1].after == 1000
    and lines[1].admin == "source-caps.json",
    "SC-19: a restart changes and audits nothing; after a world rollback the file's cap is put back, audited")

ctx.files()[FILE] = { lines = {}, opens = 0 }   -- emptied by a full disk or an editor
fire("OnServerStarted")
local told = ask(boss, "admin.system", {}).sourceCaps
local emptied = text() == "" and cap(CLEANER) == 1000 and told.errorCode == "source_caps_invalid" and told.errorDetail.code == "not_object"
put("{"); fire("OnServerStarted")
register("ScGhost")
local bootBad = cap("ScGhost") == 0 and cap(CLEANER) == 1000 and G.capsStatus().errorDetail.code == "not_object" and text() == "{"
ctx.store()[EC.MODDATA_KEY] = nil               -- a new world on the same folder
caps('"ScCleaner":1000')
fire("OnServerStarted")
check(emptied and bootBad and cap(CLEANER) == 1000 and cap(QUEST) == 0 and G.capsStatus().errorCode == nil and pay(quest, 1) == "cap_exceeded",
    "SC-20: a start on an empty or broken file tells the overview and keeps the world's caps and the file; a new world takes its caps from the file and nothing from the start before")

ctx.setOnline({}); ctx.clearSent()
