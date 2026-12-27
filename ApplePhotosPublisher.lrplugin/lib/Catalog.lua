--[[
    Catalog

    Writes to the Lightroom catalog, each of which either happens or raises.

    Only one thing can write to the catalog at a time. Left to itself, Lightroom raises the
    moment something else is writing. Told how long to wait, it raises nothing when the wait
    runs out: it answers 'aborted' and the write is skipped, which is easily taken for a write
    that happened. These wait, and raise when the wait runs out.

    Both yield, so only LrTasks.pcall can go around them.
]]

local pluginLoad = require 'PluginModuleLoader'
local Trace = pluginLoad 'lib/Trace'

local M = {}

--- How many seconds a write waits for its turn.
local TIMEOUT = 30

local function checked(what, gate)
    local finish = Trace.start('catalog.write', { what = what })
    local answer = gate({ timeout = TIMEOUT })
    finish({ answer = answer })
    if answer == 'aborted' then
        error('Lightroom was busy with other changes for ' .. TIMEOUT .. ' seconds.', 0)
    end
end

--- Write to the catalog in one transaction, with an entry on the undo stack.
--- @param catalog LrCatalog The active catalog
--- @param name string What is being done, which the Undo menu shows
--- @param fn function Makes the changes
function M.write(catalog, name, fn)
    checked(name, function(timeout) return catalog:withWriteAccessDo(name, fn, timeout) end)
end

--- Write the plugin's own fields in one transaction, off the undo stack and without marking
--- photos as changed.
--- @param catalog LrCatalog The active catalog
--- @param what string What is being done, for the log
--- @param fn function Makes the changes
function M.privateWrite(catalog, what, fn)
    checked(what, function(timeout) return catalog:withPrivateWriteAccessDo(fn, timeout) end)
end

return M
