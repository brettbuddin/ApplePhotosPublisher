--[[
    Leftovers

    Old copies that should have been deleted from Apple Photos and were not.

    By the time a replaced copy is deleted, the photo and its collections all name the new
    one, so a refused or failed deletion would leave a copy nothing can name again. Those are
    written down on the catalog here and offered again the next time copies are deleted.
]]

local LrTasks = import 'LrTasks'

local pluginLoad = require 'PluginModuleLoader'
local Importer = pluginLoad 'lib/Importer'
local logger = pluginLoad 'lib/Logger'

local M = {}

--- Catalog property holding the identifiers, separated by spaces, which they never contain.
M.PROP_LEFTOVERS = 'leftoverCopies'

--- The copies still waiting to be deleted.
--- @param catalog LrCatalog The active catalog
--- @return table Array of Apple Photos local identifiers
function M.list(catalog)
    local identifiers = {}
    local ok, value = LrTasks.pcall(function()
        return catalog:getPropertyForPlugin(_PLUGIN, M.PROP_LEFTOVERS)
    end)
    if not ok then
        logger:error('Could not read the copies left to delete: ' .. tostring(value))
        return identifiers
    end
    for identifier in (value or ''):gmatch('%S+') do
        table.insert(identifiers, identifier)
    end
    return identifiers
end

--- Replace the recorded list. Through the private gate, to stay off the undo stack.
---
--- Never raises: this runs at the end of a publish that has otherwise succeeded. LrTasks.pcall
--- because the write gate yields.
local function store(catalog, identifiers)
    local ok, err = LrTasks.pcall(function()
        catalog:withPrivateWriteAccessDo(function()
            catalog:setPropertyForPlugin(_PLUGIN, M.PROP_LEFTOVERS,
                #identifiers > 0 and table.concat(identifiers, ' ') or nil)
        end)
    end)
    if not ok then
        logger:error('Could not record the copies left to delete ('
            .. table.concat(identifiers, ' ') .. '): ' .. tostring(err))
    end
end

--- Delete replaced copies, along with any left over from before.
---
--- One helper call for all of them, so there is one confirmation dialog. A leftover that a
--- collection names again, as undoing a publish can cause, is not deleted.
---
--- @param catalog LrCatalog The active catalog
--- @param index table An index from `Albums.buildIndex`
--- @param superseded table Array of identifiers that have just been replaced
--- @return table Result from the helper, with `remaining`, how many copies are left to delete
function M.delete(catalog, index, superseded)
    local recorded = M.list(catalog)
    local deletions, inUse, seen = {}, {}, {}

    for _, identifier in ipairs(superseded) do
        if not seen[identifier] then
            seen[identifier] = true
            table.insert(deletions, identifier)
        end
    end
    for _, identifier in ipairs(recorded) do
        if not seen[identifier] then
            seen[identifier] = true
            table.insert(index.byAsset[identifier] and inUse or deletions, identifier)
        end
    end

    if #deletions == 0 then
        return { status = Importer.STATUS_SUCCESS, deletedCount = 0, remaining = 0 }
    end

    logger:info('Deleting ' .. #deletions .. ' old copies, '
        .. #superseded .. ' of them just replaced')
    local result = Importer.deletePhotos(deletions)
    if result.status == Importer.STATUS_SUCCESS then
        logger:info('Deleted ' .. result.deletedCount .. ' old copies')
        result.remaining = 0
        if #recorded > 0 then
            store(catalog, inUse)
        end
    else
        logger:error('Keeping a note of ' .. #deletions .. ' old copies that were not deleted: '
            .. (result.errorMessage or result.errorCode or 'Unknown error'))
        result.remaining = #deletions
        for _, identifier in ipairs(inUse) do
            table.insert(deletions, identifier)
        end
        store(catalog, deletions)
    end
    return result
end

return M
