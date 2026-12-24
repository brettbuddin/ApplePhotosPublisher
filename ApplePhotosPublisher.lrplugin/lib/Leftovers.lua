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

--- How long to wait for the catalog before giving up on writing the list, in seconds.
local WRITE_TIMEOUT = 10

--- How many published assets are looked for to tell which library Photos is on.
local WITNESS_PHOTOS = 100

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
    if not ok or outcome == 'aborted' then
        logger:error('Could not update the list of copies left to delete'
            .. (#failed > 0 and (' (' .. table.concat(failed, ' ') .. ' were not deleted)') or '')
            .. ': ' .. tostring(outcome))
    end
end

--- Whether Photos looks like the library the plugin publishes to.
---
--- The helper counts a copy Photos does not have as deleted. That is right when the user
--- deleted it and wrong when Photos is on another library, where every recorded copy would be
--- forgotten while it sits in the real one. Photos holding too few of the assets the
--- collections name is how another library shows up.
---
--- @param index table An index from `Albums.buildIndex`
--- @return boolean
local function libraryIsRecognized(index)
    local witnesses = {}
    for identifier in pairs(index.byAsset) do
        table.insert(witnesses, identifier)
    end
    -- Identifiers are random, so the first of them in order are as fair a sample as any, and
    -- the same sample each time.
    table.sort(witnesses)
    for i = #witnesses, WITNESS_PHOTOS + 1, -1 do
        witnesses[i] = nil
    end
    return not Importer.isLibraryUnrecognized(Importer.recognizeLibrary(witnesses))
end

--- Delete replaced copies, along with any left over from before.
---
--- One helper call for all of them, so there is one confirmation dialog. A leftover that a
--- collection names again, as undoing a publish can cause, is not deleted. Nor is any of them
--- while Photos does not look like the library they are in: they stay recorded for when it is.
---
--- @param catalog LrCatalog The active catalog
--- @param index table An index from `Albums.buildIndex`
--- @param superseded table Array of identifiers that have just been replaced
--- @return table Result from the helper, with `remaining`, how many copies are left to delete
function M.delete(catalog, index, superseded)
    local recorded = M.list(catalog)
    local deletions, waiting, seen = {}, {}, {}

    for _, identifier in ipairs(superseded) do
        if not seen[identifier] then
            seen[identifier] = true
            table.insert(deletions, identifier)
        end
    end
    for _, identifier in ipairs(recorded) do
        if not seen[identifier] and not index.byAsset[identifier] then
            seen[identifier] = true
            table.insert(waiting, identifier)
        end
    end

    if #waiting > 0 and not libraryIsRecognized(index) then
        logger:error('Leaving ' .. #waiting .. ' recorded copies alone, since Photos does not '
            .. 'look like the library they are in')
        waiting = {}
    end
    for _, identifier in ipairs(waiting) do
        table.insert(deletions, identifier)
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
            local gone = {}
            for _, identifier in ipairs(deletions) do
                gone[identifier] = true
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
