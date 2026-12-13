-- A cutover is one offline directory move. Never merge two views of the same history in Lua.
require "MinidoracatEconomy/ECCore"
local EC = MinidoracatEconomy
local F = {}
EC.Storage = F

function F.ready()
    local base = getMyDocumentFolder()
    if type(base) ~= "string" or base == "" then return false end
    local other
    if getModStorage ~= nil then
        other = "/Lua/MinidoracatEconomy"
    -- compat-4222: remove the else branch, keep the legacy-tree check above.
    else
        other = "/mod_storage/minidoracateconomyfor42/MinidoracatEconomy"
    end
    return fileExists(base .. "/MinidoracatEconomy.switch") == false and fileExists(base .. other) == false
end

-- A Java read failure returns no values even inside a successful pcall. EOF returns one nil.
function F.line(...)
    if select("#", ...) ~= 1 then error("incomplete file read") end
    return (...)
end

function F.exists(path)
    local ok, exists = pcall(cacheFileExists, path)
    if ok then return exists end
end

-- nil means unknown; only a confirmed missing file counts as an empty history.
function F.read(path, limit)
    local ok, reader = pcall(getFileReader, path, false)
    if not ok then return nil end
    if not reader then
        if F.exists(path) == false then return {} end
        return nil
    end
    local lines = {}
    local complete = pcall(function()
        while true do
            local line = F.line(reader:readLine())
            if line == nil then return end
            if #lines >= limit then error("file too long") end
            lines[#lines + 1] = line
        end
    end)
    if not pcall(function() reader:close() end) or not complete then return nil end
    return lines
end

local PENDING = ".pending.json"

function F.clear(path)
    return F.read(path .. PENDING, 0) ~= nil
end

-- A text reader loses the final line terminator. Only append in place after seeing the LF.
local function terminatedSize(path)
    local input
    local ok, bytes = pcall(function()
        input = getFileInput(path)
        local n = input:available()
        if n > 0 and n < 2147483647 and input:skipBytes(n - 1) == n - 1 and input:read() == 10 then return n end
    end)
    if input then pcall(function() input:close() end) end
    if ok then return bytes end
end

-- PrintWriter does not report all failures. Check the entire result, not just its last line.
function F.write(path, lines, ...)
    local prefix, inPlace = ...
    if not F.ready() then return false end
    local ok, writer = pcall(getFileWriter, path, true, inPlace == true)
    if not ok or not writer then return false, "open" end
    local wrote = pcall(function()
        if prefix and not inPlace then for _, line in ipairs(prefix) do writer:writeln(line) end end
        for _, line in ipairs(lines) do writer:writeln(line) end
    end)
    if not pcall(function() writer:close() end) or not wrote then return false end
    local n = prefix and #prefix or 0
    local actual = F.read(path, n + #lines)
    if not actual or #actual ~= n + #lines or F.exists(path) ~= true then return false end
    for i = 1, n do if actual[i] ~= prefix[i] then return false end end
    for i, line in ipairs(lines) do if actual[n + i] ~= line then return false end end
    return true
end

-- Only bounded snapshots and infrequent private journals use this, never the event stream.
-- Even one extra row can destroy a valid last record if the old file lacked its final LF.
function F.commit(path, lines, limit, ...)
    local append, expected = ...
    if not F.ready() or not F.clear(path) then return false end
    local old = F.read(path, limit)
    if not old or #lines + (append and #old or 0) > limit then return false end
    if type(expected) == "table" then
        if #old ~= #expected then return false end
        for i, line in ipairs(expected) do if old[i] ~= line then return false end end
    elseif expected and #old ~= expected then return false end
    local pending = path .. PENDING
    local bytes = append and #lines == 1 and #old > 0 and terminatedSize(path)
    if bytes then
        -- The verified prefix stays on disk. A partial tail can be isolated at this byte offset.
        if not F.write(pending, { "previous-bytes=" .. tostring(bytes), lines[1] }) then return false end
    else
        table.insert(old, 1, "previous-lines=" .. tostring(#old))
        if not F.write(pending, old) then return false end
        table.remove(old, 1)
    end
    local wrote, why = F.write(path, lines, append and old or nil, bytes ~= nil and bytes ~= false)
    if not wrote then
        -- Even an unsuccessful open can have truncated the destination.
        if why == "open" then
            local current = F.read(path, #old)
            if current and #current == #old then
                for i, line in ipairs(old) do if current[i] ~= line then return false end end
                if not F.write(pending, {}) then EC.log("could not clear " .. pending) end
                return false
            end
        end
        EC.log("file write unconfirmed; check " .. pending .. " before resuming")
        return false
    end
    if F.write(pending, {}) then return true end
    EC.log("could not clear " .. pending)
    return false
end

return F
