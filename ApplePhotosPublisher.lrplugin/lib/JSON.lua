--[[
    JSON

    Writes plain Lua values as JSON, for the log and the diagnostics report. Nothing here
    reads it.
]]

local M = {}

--- How deep a value is followed. A Lightroom object passed in by mistake stops here.
local MAX_DEPTH = 8

local ESCAPES = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

local function quote(text)
    -- Spelled out rather than %c, which goes by the locale. In a UTF-8 one it takes in 0x80 to
    -- 0x9F, which are the second half of letters such as É.
    local escaped = text:gsub('[%z\1-\31\127"\\]', function(character)
        return ESCAPES[character] or string.format('\\u%04x', character:byte())
    end)
    return '"' .. escaped .. '"'
end

local function encode(value, depth)
    local kind = type(value)
    if value == nil then
        return 'null'
    elseif kind == 'boolean' then
        return tostring(value)
    elseif kind == 'number' then
        if value ~= value or value == math.huge or value == -math.huge then
            return 'null'
        end
        return string.format('%.14g', value)
    elseif kind ~= 'table' then
        return quote(tostring(value))
    elseif depth >= MAX_DEPTH then
        return '"<nested>"'
    end

    local parts = {}
    if #value > 0 or next(value) == nil then
        for i = 1, #value do
            parts[i] = encode(value[i], depth + 1)
        end
        return '[' .. table.concat(parts, ',') .. ']'
    end

    local names, byName = {}, {}
    for key, item in pairs(value) do
        local name = tostring(key)
        table.insert(names, name)
        byName[name] = item
    end
    table.sort(names)
    for i, name in ipairs(names) do
        parts[i] = quote(name) .. ':' .. encode(byName[name], depth + 1)
    end
    return '{' .. table.concat(parts, ',') .. '}'
end

--- Write a value as JSON on one line.
---
--- A table with a first element is an array, as is an empty one. Any other is an object, with
--- its keys in order so that two lines can be compared. Anything JSON has no form for is
--- written as the string Lua prints it as.
---
--- @param value any
--- @return string
function M.encode(value)
    return encode(value, 0)
end

return M
