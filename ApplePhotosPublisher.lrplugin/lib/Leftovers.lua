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

--- Whether Photos has at least half of a sample of these assets.
---
--- Only a plain yes counts. With nothing to look for, or a helper that could not be run,
--- nothing has been learned about the library.
---
--- @param identifiers table Array of Apple Photos local identifiers
--- @return boolean
local function photosHolds(identifiers)
    if #identifiers == 0 then
        return false
    end
    -- Identifiers are random, so the first of them in order are as fair a sample as any, and
    -- the same sample each time.
    local sample = {}
    for _, identifier in ipairs(identifiers) do
        table.insert(sample, identifier)
    end
    table.sort(sample)
    for i = #sample, WITNESS_PHOTOS + 1, -1 do
        sample[i] = nil
    end
    return Importer.recognizeLibrary(sample).status == Importer.STATUS_SUCCESS
end

--- Whether Photos is known to be the library these copies are in.
---
--- The helper counts a copy Photos does not have as deleted. That is right when the user
--- deleted it and wrong when Photos is on another library, where every recorded copy would be
--- forgotten while it sits in the real one.
---
--- Photos holding the assets the collections name says it is the right library. Failing that,
--- so does its holding the copies themselves, since an identifier only means something in the
--- library that issued it. That keeps a catalog Photos has mostly been emptied of from
--- stranding copies that are plainly there.
---
--- @param index table An index from `Albums.buildIndex`
--- @param copies table Array of the recorded identifiers about to be deleted
--- @return boolean
local function libraryIsRecognized(index, copies)
    local witnesses = {}
    for identifier in pairs(index.byAsset) do
        table.insert(witnesses, identifier)
    end
    return photosHolds(witnesses) or photosHolds(copies)
end

--- Delete replaced copies, along with any left over from before.
---
--- One helper call for all of them, so there is one confirmation dialog. A leftover that a
--- collection names again, as undoing a publish can cause, is not deleted. Nor is any of them
--- unless Photos is known to be the library they are in: they stay recorded for when it is.
---
--- @param catalog LrCatalog The active catalog
--- @param index table An index from `Albums.buildIndex`
--- @param superseded table Array of identifiers that have just been replaced
--- @return table Result from the helper, with `remaining`, how many copies it was asked to
---   delete and did not, and `held`, how many recorded copies it was not asked about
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

    local held = 0
    if #waiting > 0 and not libraryIsRecognized(index, waiting) then
        logger:error('Leaving ' .. #waiting .. ' recorded copies alone, since Photos does not '
            .. 'look like the library they are in')
        held = #waiting
        waiting = {}
    end
    for _, identifier in ipairs(waiting) do
        table.insert(deletions, identifier)
    end

    if #deletions == 0 then
        return { status = Importer.STATUS_SUCCESS, deletedCount = 0, remaining = 0, held = held }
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
    result.held = held
    return result
end

return M
