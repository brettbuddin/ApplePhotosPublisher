--[[
    Photos Publish Service Provider

    Publish service provider for Apple Photos. Appears in Lightroom's
    Publish Services panel with change tracking and republish support.
]]

local LrApplication = import 'LrApplication'
local LrDialogs = import 'LrDialogs'
local LrErrors = import 'LrErrors'
local LrTasks = import 'LrTasks'

local pluginLoad = require 'PluginModuleLoader'
local Albums = pluginLoad 'lib/Albums'
local Assets = pluginLoad 'lib/Assets'
local Diagnostics = pluginLoad 'lib/Diagnostics'
local Importer = pluginLoad 'lib/Importer'
local Leftovers = pluginLoad 'lib/Leftovers'
local Shell = pluginLoad 'lib/Shell'
local Trace = pluginLoad 'lib/Trace'
local logger = pluginLoad 'lib/Logger'

--- Title of the dialog shown when Photos library access is missing.
local AUTHORIZATION_DIALOG_TITLE = 'Apple Photos Publisher for Lightroom Classic needs Full Access to Photos'

--- How many photos a dialog lists before pointing at the log.
local MAX_REPORTED_PHOTOS = 10

--- Tell the user that Photos library access is missing and how to fix it.
--- The importer's message names the current setting (Limited Access, no
--- access, or restricted) and the System Settings path to change it.
--- @param result table An error result from the importer
local function showAuthorizationError(result)
    LrDialogs.message(AUTHORIZATION_DIALOG_TITLE, result.errorMessage, 'critical')
end

--- Fail a collection lifecycle callback so Lightroom offers to revert the change.
---
--- The SDK responds to an error here by asking whether to undo the local change or keep it
--- while warning that the service was not updated. That is the right question for both a
--- genuine failure and a refused confirmation dialog, so the difference is only in the
--- wording, which the helper already supplies.
---
--- @param result table A result table from the helper
--- @param what string What could not be done, for the fallback message
local function failCollectionOperation(result, what)
    if Importer.isAuthorizationError(result) then
        showAuthorizationError(result)
    end
    local message = result.errorMessage or result.errorCode or ('Could not ' .. what)
    if Importer.isUserCancelled(result) then
        logger:info('User cancelled: ' .. what)
    else
        logger:error('Failed to ' .. what .. ': ' .. message)
    end
    error(message, 0)
end

--- Require a successful helper result, or fail the callback.
local function requireSuccess(result, what)
    if result.status ~= Importer.STATUS_SUCCESS then
        failCollectionOperation(result, what)
    end
end

--- Run catalog bookkeeping that must not take the publish down with it.
---
--- Letting any of this abort costs far more than getting it wrong: the run would stop before
--- deleting the assets it has just replaced, leaving duplicates in Photos with nothing left
--- to remember them by.
---
--- LrTasks.pcall rather than Lua's own, because the write gates inside yield and yielding
--- across a plain pcall is not allowed.
---
--- @param what string What was being written, for the log
--- @param fn function The function to call
--- @return any Whatever fn returned, or nil when it failed
local function tryBookkeeping(what, fn, ...)
    local ok, value = LrTasks.pcall(fn, ...)
    if not ok then
        logger:error('Could not ' .. what .. ': ' .. tostring(value))
        return nil
    end
    return value
end

--- Whether to go ahead, which is asked only when Photos does not look like the library that
--- was published to.
---
--- Asked and not refused outright, because a library the user has emptied looks the same, and
--- so does an iCloud library on a new Mac, where every photo has a new identifier. Neither
--- could be published to again.
---
--- A check that could not be made does not stop anything. What comes next needs the same
--- helper and the same access, and reports what is wrong with them itself.
---
--- @param index table An index from `Albums.buildIndex`
--- @param verb string The button that goes ahead, such as 'Publish Anyway'
--- @param consequence string What going ahead does if this is the wrong library
--- @return boolean
local function libraryAccepted(index, verb, consequence)
    if not Importer.isLibraryUnrecognized(Albums.recognizeLibrary(index)) then
        return true
    end
    local accepted = LrDialogs.confirm('Is Photos using the right library?',
        'Photos has few of the photos Lightroom has published. That usually means it is using a '
        .. 'different library. If it is, cancel, switch Photos back and try again.\n\n'
        .. consequence .. ' Go ahead only if you deleted those photos in Photos, or if this is '
        .. 'a new Mac.', verb) == 'ok'
    logger:info('Photos does not look like the library that was published to, and the user chose '
        .. (accepted and 'to go ahead' or 'to stop'))
    return accepted
end

--- A list of identifiers that keeps its order and refuses duplicates.
---
--- Several of a photo's identifiers can be the same one, and the helper is handed a list
--- rather than a set, so the dedupe has to happen here.
local function newIdentifierList()
    return { order = {}, seen = {} }
end

--- Add an identifier to a list, ignoring blanks and repeats.
local function addIdentifier(list, value)
    if value and value ~= '' and not list.seen[value] then
        list.seen[value] = true
        table.insert(list.order, value)
    end
end

--- Whether another collection's album holds the asset a photo has just been given.
---
--- A new asset is filed into the album being published and into every album its predecessor
--- was in, and the helper reports the latter. A collection whose album is not among them has
--- nothing in Photos to show for the photo, however current its identifier now is. That is
--- every other collection when the predecessor had been deleted, and it is still one of them
--- after the first of several has republished.
---
--- @param result table A successful per-photo result from the helper, for an imported photo
--- @param collection LrPublishedCollection Another collection publishing the photo
--- @return boolean
local function albumHolds(result, collection)
    local uuid = Albums.albumUuid(collection:getRemoteId())
    if not uuid or Albums.isDefaultCollection(collection) then
        -- No album to be missing from: the default collection never has one, and a collection
        -- published before albums existed has its album filled by Reconcile.
        return true
    end
    for _, album in ipairs(result.albumsRestored or {}) do
        if Albums.albumUuid(album.identifier) == uuid then
            return true
        end
    end
    return false
end

--- Lightroom publish/export service provider table.
--- @class PhotosServiceProvider
local provider = {}

--- Render to a temporary location; Lightroom manages cleanup.
provider.canExportToTemporaryLocation = true
--- Only incremental (change-tracked) publishing is supported.
provider.supportsIncrementalPublish = 'only'
--- Hide every export dialog section. Location, naming and post-processing are
--- irrelevant, and the rest are fixed by FIXED_EXPORT_SETTINGS, so showing them
--- would offer choices that never take effect.
provider.hideSections = {
    'exportLocation',
    'fileNaming',
    'fileSettings',
    'imageSettings',
    'outputSharpening',
    'metadata',
    'watermarking',
    'postProcessing',
}
--- Only JPEG output is supported.
provider.allowFileFormats = { 'JPEG' }

--- Output settings applied to every export and publish, whatever is saved.
--- Metadata is embedded in full because Photos reads title, caption, keywords,
--- location and date from the file.
local FIXED_EXPORT_SETTINGS = {
    LR_format = 'JPEG',
    LR_jpeg_quality = 1,
    LR_jpeg_useLimitSize = false,
    LR_export_colorSpace = 'sRGB',
    LR_size_doConstrain = false,
    LR_outputSharpeningOn = false,
    LR_includeFaceTagsInIptc = true,
    LR_metadata_keywordOptions = 'flat',
    LR_embeddedMetadataOption = 'all',
    LR_removeLocationMetadata = false,
    LR_useWatermark = false,
}

--- Called at the start of every export and publish, before rendering.
--- Applies FIXED_EXPORT_SETTINGS over whatever the service has saved.
--- @param exportSettings table Lightroom export settings for this session
function provider.updateExportSettings(exportSettings)
    for key, value in pairs(FIXED_EXPORT_SETTINGS) do
        exportSettings[key] = value
    end
end

--- Returns UI sections displayed at the top of the publish/export dialog.
--- Shows a single "Apple Photos" section with a description of the service.
--- @param f table Lightroom view factory
--- @param propertyTable table Lightroom export property table
--- @return table Array of dialog section descriptors
function provider.sectionsForTopOfDialog(f, propertyTable)
    return {
        {
            title = 'Apple Photos',
            f:row {
                f:static_text {
                    title = 'Photos will be published to Apple Photos.\n\nCollections you add become albums. The built-in Apple Photos collection files nothing: it just gets photos into your library. Previously published photos will be replaced and their album memberships restored.',
                    fill_horizontal = 1,
                },
            },
        },
    }
end

--- Configures collection behavior for the publish service.
--- Creates a non-deletable default collection named "Apple Photos". Users can add
--- collections, which mirror to albums in Photos.
--- @param publishSettings table Current publish settings
--- @return table Collection behavior configuration
function provider.getCollectionBehaviorInfo(publishSettings)
    return {
        defaultCollectionName = 'Apple Photos',
        defaultCollectionCanBeDeleted = false,
        canAddCollection = true,
        -- Collection sets are not offered. They would mirror to Photos folders, and
        -- deleting a folder in Photos is recursive: it takes every album inside with it,
        -- including one the user had dragged in that belongs to a collection still being
        -- published. Albums all sit at the top level instead.
        maxCollectionSetDepth = 0,
    }
end

--- Photos calls these albums, so the panel's menus should too.
provider.titleForPublishedCollection = 'Album'
provider.titleForPublishedCollection_standalone = 'Album'
provider.titleForPublishedSmartCollection = 'Smart Album'
provider.titleForPublishedSmartCollection_standalone = 'Smart Album'
provider.titleForGoToPublishedCollection = 'Show in Photos'

--- Declares which metadata changes should mark a photo for republish.
--- Triggers on: title, caption, keywords, GPS, date created, rating.
--- All other metadata fields are ignored.
--- @param publishSettings table Current publish settings
--- @return table Map of metadata field names to boolean
function provider.metadataThatTriggersRepublish(publishSettings)
    return {
        default = false,
        title = true,
        caption = true,
        keywords = true,
        gps = true,
        dateCreated = true,
        rating = true,
    }
end

--- Name what a published photo should have in Photos and does not.
--- @param result table A successful per-photo result from the helper
--- @return string|nil Such as 'album "Trip", favorite', or nil when nothing is missing
local function describeMissing(result)
    local parts = {}
    for _, album in ipairs(result.albumsFailed) do
        -- The helper sends an album with no title as an empty one.
        local title = album.title
        if not title or title == '' then
            title = 'Untitled'
        end
        table.insert(parts, 'album "' .. title .. '"')
    end
    if result.favoriteFailed then
        table.insert(parts, 'favorite')
    end
    return #parts > 0 and table.concat(parts, ', ') or nil
end

--- Whether the copy a photo replaced is the only record of something it had.
---
--- Its favorite status is, and so are the albums it was in. The album being published to is
--- not: the collection says the photo belongs there, so reconciling puts it back, and a photo
--- new to the collection was never in that album to begin with.
---
--- @param result table A successful per-photo result from the helper
--- @param targetUuid string|nil The UUID of the album being published to
--- @return boolean
local function onlyOldCopyRecords(result, targetUuid)
    if result.favoriteFailed then
        return true
    end
    for _, album in ipairs(result.albumsFailed) do
        if not targetUuid or Albums.albumUuid(album.identifier) ~= targetUuid then
            return true
        end
    end
    return false
end

--- Batch-imports rendered photos into Apple Photos.
---
--- The batch carries its album, so the helper creates the album, imports the photos and
--- sets their membership within the single launch publishing already costs.
---
--- Nothing is written to the catalog here, and Lightroom is not told that any photo is
--- published. Every photo's outcome is collected instead and applied afterwards in one
--- transaction each, which keeps a large republish to a single undo entry rather than one per
--- photo.
---
--- @param progressScope LrProgressScope Active progress scope for cancellation and status
--- @param renditionPhotos table Array of {rendition, photo, path, previousIdentifier, reuseIdentifier}
--- @param context table {album, localCollectionId, index}
--- @return table Outcome with updates, repoints, superseded, incomplete, forget, republish and reused
--- @return table|nil The album the helper resolved, as {identifier, created}
local function importPhotoBatch(progressScope, renditionPhotos, context)
    local batchPhotos = {}
    for _, rp in ipairs(renditionPhotos) do
        -- Results are matched on Lightroom's identifier for the photo, the same key the index
        -- and the reuse decision use, rather than on the path, which nothing guarantees is
        -- unique. Two photos taking each other's result would record one's asset on the other
        -- and delete the asset that was really theirs.
        rp.id = tostring(rp.photo.localIdentifier)
        table.insert(batchPhotos, {
            id = rp.id,
            path = rp.path,
            previousIdentifier = rp.previousIdentifier,
            reuseIdentifier = rp.reuseIdentifier,
        })
    end

    local outcome = {
        updates = {},
        repoints = {},
        superseded = {},
        incomplete = {},
        kept = 0,
        forget = {},
        republish = {},
        reused = 0,
        published = 0,
    }

    if progressScope:isCanceled() then
        return outcome, nil
    end

    progressScope:setCaption('Importing to Apple Photos...')
    logger:info('Starting batch import of ' .. #batchPhotos .. ' photos')
    local batchResult = Importer.importPhotos(batchPhotos, context.album)

    if batchResult.status == Importer.STATUS_SUCCESS then
        -- The album the helper filed the batch into, which it may only just have made.
        local targetUuid = Albums.albumUuid((batchResult.album and batchResult.album.identifier)
            or (context.album and context.album.identifier))
        for _, rp in ipairs(renditionPhotos) do
            local result = batchResult.results[rp.id]
            if result and result.status == Importer.STATUS_SUCCESS
                and (result.localIdentifier or '') == '' then
                -- Taken as it is, every copy the plugin knows of would be one the photo no
                -- longer has, and all of them would be deleted.
                result = {
                    status = Importer.STATUS_ERROR,
                    errorMessage = 'Photos imported this photo without saying which copy it is. '
                        .. 'There may be an extra copy of it in Photos.',
                }
            end

            if result and result.status == Importer.STATUS_SUCCESS then
                -- The photo now has this asset, whatever any collection thinks.
                table.insert(outcome.updates, {
                    photo = rp.photo,
                    identifier = result.localIdentifier,
                    url = result.url,
                    rendition = rp.rendition,
                    reused = result.reused,
                })

                -- Everything else the plugin held for this photo is a leftover: the version
                -- just replaced, and any copy a collection had drifted onto.
                local superseded = Albums.supersededAssets(
                    context.index, rp.photo, result.localIdentifier)
                local missing = describeMissing(result)
                local keepPrevious = onlyOldCopyRecords(result, targetUuid)
                local kept = nil
                local replaced = {}
                for _, remoteId in ipairs(superseded) do
                    if keepPrevious and remoteId == rp.previousIdentifier then
                        -- The only record of the albums and favorite status that did not make
                        -- it onto the new copy, so it is not ours to throw away.
                        kept = remoteId
                        outcome.kept = outcome.kept + 1
                    else
                        table.insert(outcome.superseded, remoteId)
                        table.insert(replaced, remoteId)
                    end
                end
                if missing then
                    -- Named as the dialog names it, which sends the reader here for the
                    -- photos it had no room to list.
                    local name = rp.photo:getFormattedMetadata('fileName') or 'A photo'
                    -- Marked one by one, since a batch can keep some old copies and not others.
                    table.insert(outcome.incomplete,
                        name .. ': ' .. missing .. (kept and ' (old copy kept)' or ''))
                    logger:error('Could not restore ' .. missing .. ' on ' .. name .. ' ('
                        .. result.localIdentifier .. ')'
                        .. (kept and (', old copy kept: ' .. kept) or ''))
                end

                -- The other collections publishing this photo are told about the asset
                -- before it is deleted out from under them. One whose album did not get the
                -- asset keeps asking to publish, since that is what files it there. A reused
                -- asset is where it was, so no album has lost it and none is asked to.
                for _, entry in ipairs(Albums.staleEntries(
                    context.index, rp.photo, result.localIdentifier, context.localCollectionId)) do
                    table.insert(outcome.repoints, {
                        publishedPhoto = entry.publishedPhoto,
                        identifier = result.localIdentifier,
                        url = result.url,
                        name = entry.collection:getName(),
                        needsPublish = not result.reused
                            and not albumHolds(result, entry.collection),
                    })
                end

                -- One line per photo, because the trail from a Lightroom photo to the asset
                -- it ended up with, and to the ones it replaced, is the only way to work out
                -- afterwards what a publish actually did.
                local line
                if result.reused then
                    outcome.reused = outcome.reused + 1
                    line = 'Reused existing asset -> ' .. result.localIdentifier
                else
                    outcome.published = outcome.published + 1
                    line = 'Published photo -> ' .. result.localIdentifier
                end
                if #replaced > 0 then
                    line = line .. ', replacing ' .. table.concat(replaced, ' ')
                end
                logger:info(line)
            else
                local errorMsg = 'Unknown error'
                if result then
                    errorMsg = result.errorMessage or result.errorCode or 'Unknown error'
                end
                if result and Importer.isReuseMissing(result) then
                    -- The asset the photo was keeping has been deleted in Photos. Forgetting
                    -- it means the next publish renders and imports instead of skipping the
                    -- render on the strength of an identifier that leads nowhere. The other
                    -- collections still name it and would offer it straight back, so they are
                    -- marked as needing to republish, which they do.
                    table.insert(outcome.forget, rp.photo)
                    for _, entry in ipairs(Albums.entries(context.index, rp.photo)) do
                        table.insert(outcome.republish, entry.publishedPhoto)
                    end
                end
                rp.rendition:uploadFailed(errorMsg)
                logger:error('Failed to import photo: ' .. errorMsg)
            end
        end
    else
        local errorMsg = batchResult.errorMessage or batchResult.errorCode or 'Batch import failed'
        logger:error('Batch import failed: ' .. errorMsg)
        if Importer.isAuthorizationError(batchResult) then
            showAuthorizationError(batchResult)
        end
        for _, rp in ipairs(renditionPhotos) do
            rp.rendition:uploadFailed(errorMsg)
        end
        -- Photos the helper had imported before it failed. Their albums may be incomplete and
        -- the next publish imports them again, so these copies are only duplicates.
        for _, identifier in ipairs(batchResult.stranded or {}) do
            table.insert(outcome.superseded, identifier)
        end
    end

    return outcome, batchResult.album
end

--- Record the assets a batch came to, on the photos and then on the collection.
---
--- In that order, because only the photo's half can be refused. A collection naming an asset
--- its photo does not would have the next publish take the older one for the photo's own, and
--- delete the newer. The other way round is what `Albums.staleEntries` looks for and repairs.
---
--- When the photos cannot be written, the batch is turned into one that failed: Lightroom is
--- told so for every photo, the new copies are the ones to delete, and the copies they would
--- have replaced stay. The catalog is as it was, so the next publish starts clean.
---
--- @param catalog LrCatalog The active catalog
--- @param outcome table The outcome of the batch import, changed in place when it fails
local function recordAssets(catalog, outcome)
    local ok, err = LrTasks.pcall(Assets.record, catalog, outcome.updates)
    if ok then
        for _, update in ipairs(outcome.updates) do
            update.rendition:recordPublishedPhotoId(update.identifier)
            update.rendition:recordPublishedPhotoUrl(update.url)
        end
        return
    end

    logger:error('Could not record the assets on the photos, so none of them count as '
        .. 'published: ' .. tostring(err))
    outcome.superseded = {}
    for _, update in ipairs(outcome.updates) do
        update.rendition:uploadFailed('The photo could not be recorded as published. '
            .. tostring(err))
        -- A reused asset was in Photos before this and is still the photo's own.
        if not update.reused then
            table.insert(outcome.superseded, update.identifier)
        end
    end
    outcome.repoints = {}
    outcome.incomplete = {}
end

--- Say which photos are missing from an album or lost their favorite status.
---
--- The photos themselves are published, so this is not a failure Lightroom can show against
--- them, and nothing else would tell the user.
---
--- @param outcome table The outcome of the batch import
local function reportIncomplete(outcome)
    if #outcome.incomplete == 0 then
        return
    end

    local lines = {}
    for i = 1, math.min(#outcome.incomplete, MAX_REPORTED_PHOTOS) do
        table.insert(lines, outcome.incomplete[i])
    end
    if #outcome.incomplete > #lines then
        table.insert(lines, 'and ' .. (#outcome.incomplete - #lines) .. ' more, listed in the log')
    end

    local message = 'These photos were published, but Photos did not accept all of their albums '
        .. 'or their favorite status:\n\n' .. table.concat(lines, '\n')
        .. '\n\nPlease set these yourself in Photos.'
    if outcome.kept > 0 then
        message = message .. ' Where an old copy was kept, it is still in Photos so you can '
            .. 'check it. Delete it there when you are done, because the plugin will not.'
    end
    LrDialogs.message('Some albums or favorites were not restored', message, 'warning')
end

--- Deletes the assets a batch import left behind.
--- @param progressScope LrProgressScope Active progress scope for status updates
--- @param catalog LrCatalog The active catalog
--- @param index table The index this publish was built on
--- @param superseded table Array of Apple Photos local identifiers to delete
local function deleteOldVersions(progressScope, catalog, index, superseded)
    if #superseded == 0 then
        return
    end

    progressScope:setCaption('Cleaning up old versions...')
    local result = Leftovers.delete(catalog, index, superseded)
    if result.status == Importer.STATUS_SUCCESS or Importer.isUserCancelled(result) then
        return
    end
    if Importer.isAuthorizationError(result) then
        showAuthorizationError(result)
        return
    end
    LrDialogs.message('Old copies are still in Photos',
        'Some copies that are no longer needed could not be deleted. The '
        .. 'plugin will try again the next time it replaces a photo, or when you reconcile '
        .. 'albums.\n\n' .. (result.errorMessage or result.errorCode or 'Unknown error'), 'warning')
end

--- Main publish entry point called by Lightroom after photos are rendered.
---
--- Runs two passes over the renditions. The first decides which photos can keep the asset
--- they already have, because `skipRender` has to be called before rendering starts. The
--- second collects the rendered files and hands the batch, with its album, to the helper.
---
--- @param functionContext LrFunctionContext Lightroom function context for cleanup
--- @param exportContext LrExportContext Context providing renditions and progress
function provider.processRenderedPhotos(functionContext, exportContext)
    local nPhotos = exportContext.exportSession:countRenditions()
    local progressScope = exportContext:configureProgress({
        title = string.format('Publishing %d photos to Apple Photos', nPhotos),
    })

    local catalog = LrApplication.activeCatalog()
    local collection = exportContext.publishedCollection
    local info = exportContext.publishedCollectionInfo
    local localCollectionId = collection and collection.localIdentifier

    -- One walk of the plugin's published photos answers every question this publish asks
    -- about the photos in it.
    local index = Albums.buildIndex(catalog)
    logger:info('Indexed ' .. Albums.describeIndex(index))
    if collection and index.collections == 0 then
        -- The collection being published is in there by definition, so an empty index means
        -- the services could not be read. Everything downstream would then quietly decide
        -- that no other collection publishes any of these photos.
        logger:error('Found no published collections to index, so other collections cannot '
            .. 'be kept in step with this publish')
    end
    Trace.log('publish', function()
        return {
            collection = localCollectionId,
            name = collection and collection:getName(),
            default = collection and Albums.isDefaultCollection(collection),
            album = collection and collection:getRemoteId(),
            photos = nPhotos,
            leftovers = Leftovers.list(catalog),
        }
    end)

    -- Before anything is rendered. A photo is published once its identifier is recorded, so
    -- stopping here leaves all of them as they were.
    if not libraryAccepted(index, 'Publish Anyway', 'Publishing to a different library imports '
            .. 'these photos there, and leaves the copies in the other one with nothing to '
            .. 'replace or delete them.') then
        LrErrors.throwCanceled()
    end

    -- Decide reuse before rendering begins, since skipRender is only honored until then.
    -- A photo whose asset is already current keeps it: re-importing would cost a render, an
    -- import and a delete to arrive back where it started, and it is the act of replacing an
    -- asset per collection that used to leave two collections holding two copies.
    --
    -- Export has no collection to ask and no album to file into, so it always imports.
    local reuseByPhoto = {}
    if collection then
        local photos = {}
        for _, rendition in exportContext.exportSession:renditions() do
            local photo = rendition.photo
            table.insert(photos, photo)
            local identifier = Albums.lastKnownAsset(index, photo)
            if identifier and Albums.assetIsCurrent(index, photo) then
                reuseByPhoto[photo.localIdentifier] = identifier
                rendition:skipRender()
            end
        end
        Diagnostics.tracePhotos('publish.photo', catalog, index, photos, function(photo)
            return {
                collection = localCollectionId,
                lastKnown = Albums.lastKnownAsset(index, photo),
                reuse = reuseByPhoto[photo.localIdentifier] ~= nil,
            }
        end)
    end

    -- Render Exports
    local renditions = {}
    for i, rendition in exportContext:renditions({ stopIfCanceled = true }) do
        if progressScope:isCanceled() then
            break
        end
        progressScope:setPortionComplete(i - 1, nPhotos)

        local reuseIdentifier = reuseByPhoto[rendition.photo.localIdentifier]
        if reuseIdentifier then
            -- Nothing was rendered, so there is no file; the helper files the asset instead.
            -- No path is sent either: a file found where this one would have been belongs to
            -- some other photo.
            table.insert(renditions, {
                rendition = rendition,
                photo = rendition.photo,
                reuseIdentifier = reuseIdentifier,
            })
        else
            local success, path = rendition:waitForRender()

            if success then
                table.insert(renditions, {
                    rendition = rendition,
                    photo = rendition.photo,
                    path = path,
                    -- The asset on the photo rather than the one on this collection's
                    -- published photo. The helper reads album memberships and favorite
                    -- status off it to restore onto the import, and the photo's own asset is
                    -- the most recent one, so it is the one carrying them.
                    previousIdentifier = Albums.lastKnownAsset(index, rendition.photo),
                })
            else
                rendition:uploadFailed(path)
            end
        end
    end
    Trace.log('publish.rendered', function()
        return { ready = #renditions, of = nPhotos, canceled = progressScope:isCanceled() }
    end)
    if #renditions == 0 or progressScope:isCanceled() then
        return
    end

    -- Import into Apple Photos
    local outcome, album = importPhotoBatch(progressScope, renditions, {
        album = collection and Albums.albumTarget(collection) or nil,
        localCollectionId = localCollectionId,
        index = index,
    })

    -- Record where Photos put things, so the next publish finds the same album rather than
    -- building another one beside it. A batch that failed can have made one too, and Lightroom
    -- takes it whatever became of the photos.
    if album and album.identifier then
        exportContext.exportSession:recordRemoteCollectionId(album.identifier)
        local uuid = Albums.albumUuid(album.identifier)
        if uuid then
            exportContext.exportSession:recordRemoteCollectionUrl('photos:albums?albumUuid=' .. uuid)
        end
        if album.created then
            logger:info('Created album for ' .. info.name .. ' -> ' .. album.identifier)
        else
            logger:info('Using existing album for ' .. info.name .. ' -> ' .. album.identifier)
        end
    end
    logger:info('Imported ' .. outcome.published .. ' photos, reused ' .. outcome.reused
        .. ' existing assets')

    -- The catalog writes, each in one transaction, and each unable to take the publish down
    -- with it. Identifiers go out to the other collections before the assets they were
    -- holding are deleted.
    recordAssets(catalog, outcome)
    if #outcome.forget > 0 then
        tryBookkeeping('forget assets that are no longer in Photos',
            Assets.forget, catalog, outcome.forget)
        tryBookkeeping('mark the other collections for republishing',
            Albums.markForRepublish, catalog, outcome.republish)
    end
    if #outcome.repoints > 0 then
        local repointed = tryBookkeeping('update the other collections',
            Albums.syncIdentifiers, catalog, outcome.repoints)
        if repointed then
            logger:info('Re-pointed ' .. repointed .. ' photos in other collections ('
                .. Albums.describeRepoints(outcome.repoints) .. ')')
        end
    end

    deleteOldVersions(progressScope, catalog, index, outcome.superseded)
    reportIncomplete(outcome)

    progressScope:done()
end

--- Called when the user removes photos from a published collection.
---
--- Removal is partitioned rather than applied uniformly. A photo still published by another
--- collection only leaves this collection's album, which is silent. A photo nothing else
--- publishes has its assets deleted, which removes them from every album anyway, so there is
--- no membership step and no way for a refused deletion to leave a photo stripped from an
--- album it is still published in.
---
--- Lightroom names assets here rather than photos, so each one is resolved back to its photo
--- first. Whether an asset may be deleted is a question about its photo, and the photo is
--- also what knows which other assets are its own.
---
--- @param publishSettings table Current publish settings
--- @param photoIDs table Array of Apple Photos local identifiers
--- @param deletedCallback function Called with each photoID once it is dealt with
--- @param localCollectionID number Lightroom local identifier for the published collection
function provider.deletePhotosFromPublishedCollection(publishSettings, photoIDs, deletedCallback,
                                                      localCollectionID)
    if #photoIDs == 0 then
        return
    end

    local catalog = LrApplication.activeCatalog()
    local collection = catalog:getPublishedCollectionByLocalIdentifier(localCollectionID)
    local index = Albums.buildIndex(catalog)

    -- The default collection has no album, whatever identifier it may still carry from
    -- before it stopped mirroring. Reading that stale identifier here would try to remove
    -- photos from an album nothing manages, and fail outright once it is deleted in Photos.
    local albumIdentifier = nil
    if collection and not Albums.isDefaultCollection(collection) then
        albumIdentifier = collection:getRemoteId()
    end

    Trace.log('removal', {
        collection = localCollectionID,
        album = albumIdentifier,
        photos = #photoIDs,
    })
    --- Tell Lightroom that a photo is dealt with.
    local function acknowledge(photoID)
        Trace.log('removal.done', { collection = localCollectionID, photoID = photoID })
        deletedCallback(photoID)
    end

    if not libraryAccepted(index, 'Remove Anyway', 'Removing these photos now takes them out of '
            .. 'Lightroom\'s collection, and leaves them in the other library with nothing to '
            .. 'delete them.') then
        -- None were passed to deletedCallback, so Lightroom keeps them for another try.
        return
    end

    local removals = newIdentifierList()
    local deletions = newIdentifierList()
    local forget = {}
    local leaveAlbum = {}
    local stranded = {}
    local deleteAsset = {}

    for _, photoID in ipairs(photoIDs) do
        Diagnostics.traceNamed('removal.photo', catalog, index, localCollectionID, photoID)
        local photo = Albums.photoFor(index, photoID)
        if photo and Albums.isPublishedElsewhere(index, photo, localCollectionID) then
            -- Both identifiers are offered: the album may hold the one this collection was
            -- naming as well as the one the photo has.
            addIdentifier(removals, photoID)
            addIdentifier(removals, Albums.assetOf(index, photo))
            table.insert(leaveAlbum, photoID)
            if Albums.isOnlyNamedBy(index, photo, photoID, localCollectionID) then
                table.insert(stranded, photoID)
            end
        else
            if photo then
                for _, remoteId in ipairs(Albums.supersededAssets(index, photo, nil)) do
                    addIdentifier(deletions, remoteId)
                end
                table.insert(forget, photo)
            else
                -- Nothing in the catalog names this asset any more, so there is no photo to
                -- ask about. Take Lightroom at its word and delete it.
                addIdentifier(deletions, photoID)
            end
            table.insert(deleteAsset, photoID)
        end
    end
    logger:info('Removing ' .. #photoIDs .. ' photos: ' .. #deleteAsset .. ' orphaned, '
        .. #leaveAlbum .. ' published elsewhere')

    -- Photos that live on elsewhere only leave this album.
    if #leaveAlbum > 0 then
        if albumIdentifier and albumIdentifier ~= '' then
            local removeResult = Importer.removeFromAlbum(albumIdentifier, removals.order)
            if Importer.isAlbumMissing(removeResult) then
                -- Deleted in Photos, so the photos have already left it.
                logger:info('The album was deleted in Photos, nothing to remove photos from')
            elseif removeResult.status ~= Importer.STATUS_SUCCESS then
                local message = removeResult.errorMessage or removeResult.errorCode or 'Remove failed'
                logger:error('Failed to remove photos from the album: ' .. message)
                if Importer.isAuthorizationError(removeResult) then
                    showAuthorizationError(removeResult)
                    return
                end
                LrErrors.throwUserError(message)
            end
        end
        Leftovers.keep(catalog, stranded)
        -- Nothing to remove them from when there is no album, so acknowledge and move on.
        for _, photoID in ipairs(leaveAlbum) do
            acknowledge(photoID)
        end
    end

    if #deleteAsset == 0 then
        return
    end

    if #deletions.order == 0 then
        -- The assets are already gone from Photos, so only Lightroom's side is left.
        for _, photoID in ipairs(deleteAsset) do
            acknowledge(photoID)
        end
        return
    end

    local deleteResult = Importer.deletePhotos(deletions.order)
    if deleteResult.status == Importer.STATUS_SUCCESS then
        tryBookkeeping('forget the deleted assets', Assets.forget, catalog, forget)
        for _, photoID in ipairs(deleteAsset) do
            acknowledge(photoID)
        end
        logger:info('Deleted ' .. deleteResult.deletedCount .. ' photos')
    else
        local errorMsg = deleteResult.errorMessage or deleteResult.errorCode or 'Delete failed'
        logger:error('Failed to delete photos: ' .. errorMsg)
        if Importer.isAuthorizationError(deleteResult) or Importer.isUserCancelled(deleteResult) then
            -- Nothing was passed to deletedCallback for these, so Lightroom keeps them in
            -- the collection for a retry once access is granted or the user agrees.
            if Importer.isAuthorizationError(deleteResult) then
                showAuthorizationError(deleteResult)
            end
            return
        end
        LrErrors.throwUserError(errorMsg)
    end
end

--- Called when the user renames a published collection.
--- @param publishSettings table Current publish settings
--- @param info table Lifecycle info, including remoteId and the new name
function provider.renamePublishedCollection(publishSettings, info)
    Diagnostics.traceInfo('collection.rename', info)
    if info.isDefaultCollection or not info.remoteId or info.remoteId == '' then
        -- Never published, so Photos has nothing under this name yet. The default collection
        -- can carry an identifier from before it stopped having an album, and that album is
        -- not the plugin's to rename any more.
        return
    end

    local result = Importer.renameAlbum(info.remoteId, info.name)
    if Importer.isAlbumMissing(result) then
        -- Deleted in Photos. Whatever makes the album again gives it the collection's name.
        logger:info('No album to rename to ' .. info.name .. ', it was deleted in Photos')
        return
    end
    requireSuccess(result, 'rename the album in Apple Photos')
    logger:info('Renamed Photos album to ' .. info.name)
end

--- Called when the user deletes a published collection.
---
--- Only the album goes; its photos stay in the library unless nothing else publishes them.
---
--- The album goes first. Refusing its confirmation dialog then leaves everything as it was.
--- Doing it the other way round means a refusal arrives after the photos have already been
--- deleted, and the question Lightroom then asks about reverting the collection cannot bring
--- them back.
---
--- Deleting the photos raises a dialog of its own. Photos left by a refusal or a failure
--- there stay in Photos, and nothing records them if the collection stays deleted. They are
--- not written down as old copies: that list spares a copy only while a collection names it,
--- and these are still their photos' own assets, which a later sweep would delete from
--- under a collection that Lightroom had put back.
---
--- @param publishSettings table Current publish settings
--- @param info table Lifecycle info, including remoteId
function provider.deletePublishedCollection(publishSettings, info)
    Diagnostics.traceInfo('collection.delete', info)
    local catalog = LrApplication.activeCatalog()
    local index = Albums.buildIndex(catalog)

    -- A collection published before albums existed has photos in Photos but no album. The
    -- default collection has none either, whatever identifier it still carries.
    local hadAlbum = not info.isDefaultCollection and info.remoteId and info.remoteId ~= ''
    if (hadAlbum or #(info.photoIds or {}) > 0) and not libraryAccepted(index, 'Delete Anyway',
            'Deleting the collection now leaves its album and photos in the other library, with '
            .. 'nothing to delete them.') then
        failCollectionOperation({ status = Importer.STATUS_ERROR,
            errorCode = 'LIBRARY_NOT_RECOGNIZED',
            errorMessage = 'Nothing was deleted from Apple Photos.' },
            'delete the album from Apple Photos')
    end
    if hadAlbum then
        requireSuccess(Importer.deleteAlbum(info.remoteId),
            'delete the album from Apple Photos')
        logger:info('Deleted Photos album ' .. info.remoteId)
    end

    -- Lightroom hands over the photos it published through this collection. The field is
    -- undocumented but the Flickr sample relies on it, so use it when it is there and settle
    -- for removing only the container when it is not.
    if not info.photoIds or #info.photoIds == 0 then
        return
    end

    local localId = info.publishedCollection and info.publishedCollection.localIdentifier
    local deletions = newIdentifierList()
    local forget = {}
    local stranded = {}
    local kept = 0
    for _, photoID in ipairs(info.photoIds) do
        Diagnostics.traceNamed('collection.photo', catalog, index, localId, photoID)
        local photo = Albums.photoFor(index, photoID)
        if photo and Albums.isPublishedElsewhere(index, photo, localId) then
            -- Still published somewhere, so the asset stays and only loses this album,
            -- which deleting the album has already seen to.
            kept = kept + 1
            if Albums.isOnlyNamedBy(index, photo, photoID, localId) then
                table.insert(stranded, photoID)
            end
        elseif photo then
            for _, remoteId in ipairs(Albums.supersededAssets(index, photo, nil)) do
                addIdentifier(deletions, remoteId)
            end
            table.insert(forget, photo)
        else
            addIdentifier(deletions, photoID)
        end
    end

    Leftovers.keep(catalog, stranded)
    if #deletions.order == 0 then
        logger:info('Kept all ' .. kept .. ' photos, other collections publish them')
        return
    end

    logger:info('Deleting ' .. #deletions.order .. ' photos with the collection, keeping '
        .. kept .. ' others publish')
    local result = Importer.deletePhotos(deletions.order)
    if result.status ~= Importer.STATUS_SUCCESS then
        -- "May", because a helper that crashed or was lost track of can have deleted them.
        -- Nothing records them once the collection is gone, so the user is told what is left
        -- to them.
        result.errorMessage = (hadAlbum
                and 'The album was deleted, but its photos may still be in Photos. ' or '')
            .. (result.errorMessage or result.errorCode or '')
            .. '\n\nIf you keep the collection deleted, delete its photos in Photos yourself.'
    end
    requireSuccess(result, 'delete the photos from Apple Photos')
    tryBookkeeping('forget the deleted assets', Assets.forget, catalog, forget)
end

--- Called for the "Show in Photos" context-menu item.
--- @param publishSettings table Current publish settings
--- @param info table Lifecycle info, including remoteId
function provider.goToPublishedCollection(publishSettings, info)
    if info.isDefaultCollection then
        LrDialogs.message('No album for this collection',
            'Publishing here puts photos in your Photos library without filing them in an '
            .. 'album. Add them to a collection to get an album.', 'info')
        return
    end

    local uuid = Albums.albumUuid(info.remoteId)
    if not uuid then
        LrDialogs.message('Not published yet',
            'Publish this album once and Apple Photos will have something to show.', 'info')
        return
    end
    Shell.openUrl('photos:albums?albumUuid=' .. uuid)
end

--- Validates a collection name before Lightroom accepts it.
--- Only cheap checks belong here; anything Photos might reject is reported when we try.
--- @param proposedName string The name as typed
--- @return boolean Whether the name is acceptable
--- @return string|nil Why it is not
function provider.validatePublishedCollectionName(proposedName)
    if not proposedName or proposedName:match('^%s*$') then
        return false, 'An album needs a name.'
    end
    return true
end

return provider
