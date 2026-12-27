--[[
    Reconcile Albums

    Sets each album's photos to exactly what its published collection holds.

    Lightroom only reports what changed, so two kinds of drift are invisible to publishing
    and need repairing out of band:

      - An album created for a collection whose photos were published before album sync
        existed starts empty, and Lightroom will never mention those photos again because
        nothing about them changed.
      - An album edited in Photos no longer matches its collection.

    Reconciles whatever published collections are selected in the Publish Services panel, or
    every collection in the service when none are.
]]

local LrApplication = import 'LrApplication'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrTasks = import 'LrTasks'

local pluginLoad = require 'PluginModuleLoader'
local Albums = pluginLoad 'lib/Albums'
local Importer = pluginLoad 'lib/Importer'
local Leftovers = pluginLoad 'lib/Leftovers'
local Trace = pluginLoad 'lib/Trace'
local logger = pluginLoad 'lib/Logger'

--- Every collection this plugin publishes, across all of its services.
local function allServiceCollections(catalog)
    local collections = {}
    for _, service in ipairs(catalog:getPublishServices(_PLUGIN.id)) do
        for _, collection in ipairs(Albums.allCollections(service)) do
            table.insert(collections, collection)
        end
    end
    return collections
end

--- The published collections the user is looking at, if any belong to this plugin.
---
--- The panel's selection can include other plugins' collections. Reconciling one of those
--- would make an album for it, overwrite the identifier its own plugin recorded, and take that
--- service's photo identifiers for ones from Photos.
local function selectedCollections(catalog)
    local owned = {}
    for _, collection in ipairs(allServiceCollections(catalog)) do
        owned[collection.localIdentifier] = true
    end

    local collections = {}
    local function consider(collection)
        if owned[collection.localIdentifier] then
            table.insert(collections, collection)
        end
    end

    for _, source in ipairs(catalog:getActiveSources()) do
        -- Sources can be strings for the special "all photographs" style views.
        if type(source) == 'table' and source.type then
            local kind = source:type()
            if kind == 'LrPublishedCollection' then
                consider(source)
            elseif kind == 'LrPublishedCollectionSet' then
                for _, child in ipairs(Albums.allCollections(source)) do
                    consider(child)
                end
            end
        end
    end
    return collections
end

--- "1 album" rather than "1 album(s)", since this ends up in front of the user.
--- @param n number
--- @param singular string
--- @param plural string
--- @return string
local function counted(n, singular, plural)
    return n .. ' ' .. (n == 1 and singular or plural)
end

LrTasks.startAsyncTask(function()
    LrFunctionContext.callWithContext('reconcileAlbums', function()
        local catalog = LrApplication.activeCatalog()

        local collections = selectedCollections(catalog)
        local scope = 'the selected albums'
        if #collections == 0 then
            collections = allServiceCollections(catalog)
            scope = 'every album'
        end

        if #collections == 0 then
            LrDialogs.message('Nothing to reconcile',
                'Set up the Apple Photos publish service and publish an album first.', 'info')
            return
        end

        if scope == 'every album' then
            -- Asked about the collections that have an album to change. The default
            -- collection has none and is skipped, so alone it is nothing to ask about.
            local withAlbums = 0
            for _, collection in ipairs(collections) do
                if not Albums.isDefaultCollection(collection) then
                    withAlbums = withAlbums + 1
                end
            end
            if withAlbums > 0 and LrDialogs.confirm(
                'Reconcile ' .. counted(withAlbums, 'collection', 'collections') .. '?',
                'No Apple Photos collection is selected, so this covers all of them. Photos you '
                .. 'added to their albums by hand in Photos will be taken out of those albums. '
                .. 'They stay in your library.', 'Reconcile All') ~= 'ok' then
                return
            end
        end

        logger:info('Reconciling ' .. #collections .. ' collections (' .. scope .. ')')

        local failures = {}
        local reconciled, skipped, repointed, deleted = 0, 0, 0, 0
        local recreated = 0
        -- Set by a failure that asking Photos to delete anything more would only repeat.
        local deletionsOff = false
        -- Shared by every collection, so Photos is asked which library it is on only once.
        local run = {}
        for _, collection in ipairs(collections) do
            local result = Albums.reconcile(collection, run)
            Trace.log('reconcile.result', function()
                return { collection = collection:getName(), result = result }
            end)
            -- Counted even when the rest failed, since the new album is in Photos either way.
            recreated = recreated + (result.recreated and 1 or 0)
            if result.status == Importer.STATUS_SUCCESS then
                if result.skipped then
                    -- The default collection has no album, so it is not one of the albums
                    -- this claims to have updated.
                    skipped = skipped + 1
                else
                    reconciled = reconciled + 1
                    repointed = repointed + (result.repointed or 0)
                    deleted = deleted + (result.deleted or 0)
                end
            else
                local message = result.errorMessage or result.errorCode or 'Unknown error'
                table.insert(failures, collection:getName() .. ': ' .. message)
                logger:error('Reconcile failed for ' .. collection:getName() .. ': ' .. message)
                if Importer.isAuthorizationError(result)
                    or Importer.isLibraryUnrecognized(result) then
                    -- Access is missing for all of them, or Photos is on another library
                    -- for all of them, so stop rather than repeat the same failure once per
                    -- collection.
                    deletionsOff = true
                    break
                end
                -- Only a failed deletion of old copies leaves copies remaining. They are
                -- recorded now and were asked about a moment ago.
                deletionsOff = deletionsOff or (result.remaining or 0) > 0
            end
        end

        -- Old copies an earlier publish could not delete. Not after a deletion in this run
        -- was refused or failed, which was this same question a moment ago, nor when Photos
        -- cannot be changed or is on another library. Any other failure is no reason to
        -- leave them.
        local remaining = 0
        if not deletionsOff and #Leftovers.list(catalog) > 0 then
            local result = Leftovers.delete(catalog, Albums.buildIndex(catalog), {})
            deleted = deleted + (result.deletedCount or 0)
            remaining = result.remaining
            if remaining > 0 and not Importer.isUserCancelled(result) then
                table.insert(failures, 'Old copies: '
                    .. (result.errorMessage or result.errorCode or 'Unknown error'))
            end
        end

        if reconciled == 0 and skipped > 0 and #failures == 0 and deleted + remaining == 0 then
            LrDialogs.message('Nothing to reconcile',
                'The Apple Photos collection has no album of its own, so there is nothing to '
                .. 'bring back in line. Select an album you added instead.', 'info')
            return
        end

        local summary = 'Updated ' .. counted(reconciled, 'album', 'albums')
            .. ' in Apple Photos to match Lightroom.'
        if recreated > 0 then
            -- Said outright, since an album coming back should not be a surprise.
            summary = summary .. '\n\nMade ' .. counted(recreated, 'album', 'albums')
                .. ' again that Photos no longer had.'
        end
        -- Whatever failed afterwards, these are marked and waiting to be published.
        local missingPhotos = 0
        for _ in pairs(run.missing or {}) do
            missingPhotos = missingPhotos + 1
        end
        if missingPhotos > 0 then
            summary = summary .. '\n\nPhotos no longer had the current copy of '
                .. counted(missingPhotos, 'photo', 'photos') .. '. Publish to put '
                .. (missingPhotos == 1 and 'it' or 'them') .. ' back.'
        end
        if repointed > 0 then
            summary = summary .. '\n\nRe-linked ' .. counted(repointed, 'photo', 'photos')
                .. ' that named an older copy.'
        end
        if deleted > 0 then
            summary = summary .. '\n\nDeleted ' .. counted(deleted, 'copy', 'copies')
                .. ' nothing publishes any more.'
        end

        if remaining > 0 then
            summary = summary .. '\n\n' .. counted(remaining, 'old copy is', 'old copies are')
                .. ' still in Photos. Reconcile again to delete '
                .. (remaining == 1 and 'it.' or 'them.')
        end

        if #failures == 0 then
            LrDialogs.message('Albums reconciled', summary, 'info')
        else
            LrDialogs.message('Some albums could not be reconciled',
                summary .. '\n\n' .. table.concat(failures, '\n'), 'warning')
        end
    end)
end)
