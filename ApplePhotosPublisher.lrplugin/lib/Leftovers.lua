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
local Trace = pluginLoad 'lib/Trace'
local logger = pluginLoad 'lib/Logger'

local M = {}

--- Catalog property holding the identifiers, separated by spaces, which they never contain.
M.PROP_LEFTOVERS = 'leftoverCopies'

--- How long to wait for the catalog before giving up on writing the list, in seconds.
local WRITE_TIMEOUT = 10

--- Split the stored value into identifiers.
--- @param value string|nil The catalog property
--- @return table Array of Apple Photos local identifiers
local function parse(value)
    local identifiers = {}
    for identifier in (value or ''):gmatch('%S+') do
        table.insert(identifiers, identifier)
    end
    return identifiers
end

--- The copies still waiting to be deleted.
--- @param catalog LrCatalog The active catalog
--- @return table Array of Apple Photos local identifiers
function M.list(catalog)
    local ok, value = LrTasks.pcall(function()
        return catalog:getPropertyForPlugin(_PLUGIN, M.PROP_LEFTOVERS)
    end)
    if not ok then
        logger:error('Could not read the copies left to delete: ' .. tostring(value))
        return {}
    end
    return parse(value)
end

--- Take copies off the recorded list and put others on it. Through the private gate, to stay
--- off the undo stack.
---
--- The list is read again inside the gate and never written back from an earlier reading.
--- Deleting waits on the helper and on the user, and another publish can record copies of its
--- own in that time, which a stale list would wipe out.
---
--- Never raises: this runs at the end of a publish that has otherwise succeeded. LrTasks.pcall
--- because the write gate yields. The gate is given time, because without a timeout it raises
--- the moment anything else is writing to the catalog.
---
--- @param catalog LrCatalog The active catalog
--- @param gone table Set of identifiers that no longer need deleting
--- @param failed table Array of identifiers that were not deleted
local function update(catalog, gone, failed)
    local finish = Trace.start('catalog.write', { what = 'update leftovers', failed = failed })
    local ok, outcome = LrTasks.pcall(function()
        return catalog:withPrivateWriteAccessDo(function()
            local identifiers, seen = {}, {}
            local function keep(identifier)
                if not gone[identifier] and not seen[identifier] then
                    seen[identifier] = true
                    table.insert(identifiers, identifier)
                end
            end
            for _, identifier in ipairs(failed) do
                keep(identifier)
            end
            for _, identifier in ipairs(
                parse(catalog:getPropertyForPlugin(_PLUGIN, M.PROP_LEFTOVERS))) do
                keep(identifier)
            end
            catalog:setPropertyForPlugin(_PLUGIN, M.PROP_LEFTOVERS,
                #identifiers > 0 and table.concat(identifiers, ' ') or nil)
        end, { timeout = WRITE_TIMEOUT })
    end)
    finish({ answer = tostring(outcome), left = Trace.enabled() and M.list(catalog) or nil })
    if not ok or outcome == 'aborted' then
        logger:error('Could not update the list of copies left to delete'
            .. (#failed > 0 and (' (' .. table.concat(failed, ' ') .. ' were not deleted)') or '')
            .. ': ' .. tostring(outcome))
    end
end

--- Delete replaced copies, along with any left over from before.
---
--- One helper call for all of them, so there is one confirmation dialog. A leftover that a
--- collection names again, as undoing a publish can cause, is not deleted.
---
--- A recorded copy comes off the list only when Photos had it to delete. The helper counts a
--- copy Photos does not have as deleted, which says nothing about where the copy is: deleted
--- by hand, or in another library, where every recorded copy would otherwise be forgotten
--- while it sits in the real one. So those stay recorded and are asked for again. That is
--- harmless: Photos does not prompt about a copy it does not have.
---
--- @param catalog LrCatalog The active catalog
--- @param index table An index from `Albums.buildIndex`
--- @param superseded table Array of identifiers that have just been replaced
--- @return table Result from the helper, with `remaining`, how many copies are left to delete
function M.delete(catalog, index, superseded)
    local recorded = M.list(catalog)
    local deletions, seen = {}, {}

    for _, identifier in ipairs(superseded) do
        if not seen[identifier] then
            seen[identifier] = true
            table.insert(deletions, identifier)
        end
    end
    for _, identifier in ipairs(recorded) do
        if not seen[identifier] and not index.byAsset[identifier] then
            seen[identifier] = true
            table.insert(deletions, identifier)
        end
    end

    Trace.log('leftovers.delete',
        { superseded = superseded, recorded = recorded, deletions = deletions })
    if #deletions == 0 then
        return { status = Importer.STATUS_SUCCESS, deletedCount = 0, remaining = 0 }
    end

    logger:info('Deleting ' .. #deletions .. ' old copies, '
        .. #superseded .. ' of them just replaced')
    -- A launch that raises says nothing about what was deleted, so the copies are written
    -- down like any that were not before the error goes on. LrTasks.pcall because launching
    -- the helper yields.
    local ok, result = LrTasks.pcall(Importer.deletePhotos, deletions)
    if not ok then
        logger:error('Keeping a note of ' .. #deletions .. ' old copies, since deleting them '
            .. 'raised: ' .. tostring(result))
        update(catalog, {}, deletions)
        error(result, 0)
    end
    if result.status == Importer.STATUS_SUCCESS then
        logger:info('Deleted ' .. result.deletedCount .. ' old copies')
        result.remaining = 0
        if #recorded > 0 then
            local gone = {}
            for _, identifier in ipairs(deletions) do
                gone[identifier] = true
            end
            for _, identifier in ipairs(result.missing or {}) do
                gone[identifier] = nil
            end
            update(catalog, gone, {})
        end
    else
        logger:error('Keeping a note of ' .. #deletions .. ' old copies that were not deleted: '
            .. (result.errorMessage or result.errorCode or 'Unknown error'))
        result.remaining = #deletions
        update(catalog, {}, deletions)
    end
    return result
end

return M
