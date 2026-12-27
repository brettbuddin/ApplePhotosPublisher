--[[
    Trace

    What the plugin saw before it acted, in the log at TRACE level.

    The rest of the log says what the plugin did. This adds what it takes to work out
    afterwards how the catalog and Photos came to disagree: which asset every collection named
    for a photo before anything was changed, what Lightroom handed each callback, what the
    helper was asked, and how long a catalog write waited and what it answered.

    It is off until the user turns it on in the Plug-in Manager, and while it is off nothing
    is read from the catalog for it.

    A line is a name and then JSON, so that grep can find it and a program can read it:

        publish.photo {"asset":"B84E8479/L0/001","photo":1234}

    Two operations can run at once and their lines mix, so a line has to say what it is about
    and not rely on the ones around it.
]]

local LrDate = import 'LrDate'
local LrTasks = import 'LrTasks'

local pluginLoad = require 'PluginModuleLoader'
local JSON = pluginLoad 'lib/JSON'
local LogFile = pluginLoad 'lib/LogFile'
local logger = pluginLoad 'lib/Logger'

local M = {}

--- Whether tracing is on. Asked each time, so the setting takes effect at once.
--- @return boolean
function M.enabled()
    return LogFile.setLevels(logger)
end

--- Log a line.
--- @param name string What it is, such as 'publish.photo'
--- @param fields table|function Plain values. A function is called for them, and only when
---     tracing is on, which is how to log what has to be asked of Lightroom. One that raises
---     costs the line its fields and nothing else.
function M.log(name, fields)
    if not M.enabled() then
        return
    end
    -- LrTasks.pcall because asking Lightroom can yield.
    local ok, json = LrTasks.pcall(function()
        return JSON.encode(type(fields) == 'function' and fields() or fields)
    end)
    logger:trace(name .. ' ' .. (ok and json or JSON.encode({ unreadable = tostring(json) })))
end

--- Log the start of something that takes time, and get back what logs its end.
---
--- Something that raises never gets to its end, so a start with no end is one that raised.
---
--- @param name string What it is, such as 'catalog.write'
--- @param fields table Plain values, on both lines
--- @return function Call with a table of what came of it
function M.start(name, fields)
    if not M.enabled() then
        return function() end
    end
    local started = LrDate.currentTime()
    M.log(name .. '.start', fields)
    return function(outcome)
        M.log(name .. '.end', function()
            local line = { seconds = math.floor((LrDate.currentTime() - started) * 1000 + 0.5) / 1000 }
            for _, values in ipairs({ fields, outcome }) do
                for key, value in pairs(values) do
                    line[key] = value
                end
            end
            return line
        end)
    end
end

return M
