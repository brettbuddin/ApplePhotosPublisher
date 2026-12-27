--[[
    Albums

    Maps Lightroom's published collections onto Apple Photos albums.

    Lightroom only ever reports deltas, and it reports them per collection, so this module
    also answers the questions a delta cannot: which collections publish a given photo, which
    asset that photo has, and what an album's membership ought to be.

    Those questions are all keyed on the photo rather than on an Apple Photos identifier.
    Keying them on the identifier made every answer conditional on the collections already
    agreeing about the photo, so the moment two of them disagreed nothing could see the
    disagreement, let alone repair it. Assets.lua has the rest of that story.
]]

local LrTasks = import 'LrTasks'

local pluginLoad = require 'PluginModuleLoader'
local Assets = pluginLoad 'lib/Assets'
local Catalog = pluginLoad 'lib/Catalog'
local Importer = pluginLoad 'lib/Importer'
local Leftovers = pluginLoad 'lib/Leftovers'
local Trace = pluginLoad 'lib/Trace'
local logger = pluginLoad 'lib/Logger'

local M = {}

--- Whether this is the built-in default collection.
---
--- The default collection means "in the Photos library, filed in no album". It is the way to
--- publish a photo without organizing it, so it gets no album of its own. Only the
--- collections the user creates mirror to albums.
---
--- @param collection LrPublishedCollection The published collection
--- @return boolean
function M.isDefaultCollection(collection)
    local summary = collection:getCollectionInfoSummary()
    return summary ~= nil and summary.isDefaultCollection == true
end

--- The album target to send with a publish, mirroring this collection.
---
--- Returns nil for the default collection, which has no album: publishing there means
--- getting the photo into the library without filing it anywhere.
---
--- @param collection LrPublishedCollection The collection being published
--- @return table|nil {identifier, name}, or nil when there is no album
function M.albumTarget(collection)
    if M.isDefaultCollection(collection) then
        return nil
    end

    return {
        identifier = collection:getRemoteId(),
        name = collection:getName(),
    }
end

--- Every published collection in a service.
--- Collection sets are not offered, so these are all top level.
--- @param publishService LrPublishService
--- @return table Array of LrPublishedCollection
function M.allCollections(publishService)
    return publishService:getChildCollections()
end

--- A deep link to an asset, shown in the album it was published through.
--- @param albumIdentifier string|nil The album's local identifier
--- @param assetIdentifier string The asset's local identifier
--- @return string The photos: URL
function M.assetUrl(albumIdentifier, assetIdentifier)
    local assetUuid = M.albumUuid(assetIdentifier)
    local albumUuid = M.albumUuid(albumIdentifier)
    if albumUuid then
        return 'photos:albums?albumUuid=' .. albumUuid .. '&assetUuid=' .. assetUuid
    end
    return 'photos://asset?assetLocalIdentifier=' .. assetUuid
end

--- Index every photo this plugin publishes, keyed by the photo.
---
--- Walks the services rather than calling `photo:getContainedPublishedCollections()`, which
--- omits smart published collections. Missing one of those would let us delete an asset a
--- smart collection still points at.
---
--- Built once per operation. The questions here used to be answered by walking the services
--- per photo, which cost a full pass over every published photo in the plugin for each photo
--- in the batch.
---
--- Spans every service of the plugin, not just the one being published, because the asset is
--- recorded on the photo and a photo published by two services therefore has one asset
--- between them. The helper only ever works on the system photo library, so two services
--- really are two views of the same place.
---
--- @param catalog LrCatalog The active catalog
--- @return table Index with byPhoto, byAsset, collections and photos
function M.buildIndex(catalog)
    local index = { collections = 0, photos = 0, byPhoto = {}, byAsset = {}, assets = {} }

    for _, service in ipairs(catalog:getPublishServices(_PLUGIN.id)) do
        for _, collection in ipairs(M.allCollections(service)) do
            index.collections = index.collections + 1
            local assets = {}
            table.insert(index.assets, assets)
            for _, publishedPhoto in ipairs(collection:getPublishedPhotos()) do
                local photo = publishedPhoto:getPhoto()
                local key = photo.localIdentifier
                local remoteId = publishedPhoto:getRemoteId()
                index.photos = index.photos + 1

                local entries = index.byPhoto[key]
                if not entries then
                    entries = {}
                    index.byPhoto[key] = entries
                end
                table.insert(entries, {
                    collection = collection,
                    publishedPhoto = publishedPhoto,
                    remoteId = remoteId,
                    photo = photo,
                })

                if remoteId and remoteId ~= '' then
                    table.insert(assets, remoteId)
                    local holder = index.byAsset[remoteId]
                    if not holder then
                        holder = { photo = photo, keys = {} }
                        index.byAsset[remoteId] = holder
                    end
                    holder.keys[key] = true
                end
            end
        end
    end

    return index
end

--- One line describing what an index actually covers.
--- @param index table An index from `buildIndex`
--- @return string
function M.describeIndex(index)
    if not index then
        return 'no index was built'
    end
    return index.collections .. ' collections, ' .. index.photos .. ' published photos'
end

--- Every collection in the plugin that publishes this photo.
--- @param index table An index from `buildIndex`
--- @param photo LrPhoto
--- @return table Array of {collection, publishedPhoto, remoteId, photo}
function M.entries(index, photo)
    if not index or not photo then
        return {}
    end
    return index.byPhoto[photo.localIdentifier] or {}
end

--- The photo an asset belongs to, as far as the catalog knows.
--- Used to answer a removal, which names assets rather than photos.
--- @param index table An index from `buildIndex`
--- @param remoteId string An Apple Photos identifier
--- @return LrPhoto|nil
function M.photoFor(index, remoteId)
    if not index or not remoteId or remoteId == '' then
        return nil
    end
    local holder = index.byAsset[remoteId]
    return holder and holder.photo or nil
end

--- Whether any collection other than the given one still publishes this photo.
--- @param index table An index from `buildIndex`
--- @param photo LrPhoto
--- @param excludeLocalId number|nil Local identifier of the collection to ignore
--- @return boolean
function M.isPublishedElsewhere(index, photo, excludeLocalId)
    for _, entry in ipairs(M.entries(index, photo)) do
        if entry.collection.localIdentifier ~= excludeLocalId then
            return true
        end
    end
    return false
end

-- Photos whose identifier was not taken for their own, so that each is said once.
local doubted = {}

--- The asset this photo has in Apple Photos, or nil when it has none of its own.
---
--- Settles the one thing the photo cannot say: whose an identifier is that was recorded before
--- its owner was. A collection publishing this photo as that asset vouches for it. So does the
--- photo having no virtual copies and not being one, since it was then handed nothing. Left
--- with neither, it does not count. That can leave an old copy behind in Photos, where the
--- other mistake would be to delete another photo's.
---
--- @param index table An index from `buildIndex`
--- @param photo LrPhoto
--- @return string|nil
function M.assetOf(index, photo)
    local identifier, own = Assets.identifier(photo)
    if not identifier or own then
        return identifier
    end
    for _, entry in ipairs(M.entries(index, photo)) do
        if entry.remoteId == identifier then
            return identifier
        end
    end
    if Assets.hasCopies(photo) then
        if not doubted[photo.localIdentifier] then
            doubted[photo.localIdentifier] = true
            logger:info('Ignoring ' .. identifier .. ' on photo ' .. photo.localIdentifier
                .. ', which may belong to its master or a virtual copy of it')
        end
        return nil
    end
    return identifier
end

--- The asset the plugin last knew this photo by.
---
--- The identifier on the photo, falling back to whatever its collections hold. The fallback is
--- for a photo published before the asset moved onto the photo. It keeps such a photo from
--- being republished as though it had never been in Photos at all: its album memberships and
--- favorite status are read off this.
---
--- @param index table An index from `buildIndex`
--- @param photo LrPhoto
--- @return string|nil
function M.lastKnownAsset(index, photo)
    local identifier = M.assetOf(index, photo)
    if identifier then
        return identifier
    end
    for _, entry in ipairs(M.entries(index, photo)) do
        if entry.remoteId and entry.remoteId ~= '' then
            return entry.remoteId
        end
    end
    return nil
end

--- Whether the asset this photo has can be published as it stands.
---
--- A photo joining another collection does not need a new asset: the one it already has is
--- current, and replacing it costs a render, an import and a delete to arrive back where it
--- started. Lightroom's edited flag is what reports that, so a collection has to be publishing
--- the photo already for anything to vouch for the asset. A photo whose only claim is the
--- identifier on itself gets a fresh asset, since nothing says that identifier predates the
--- last edit.
---
--- @param index table An index from `buildIndex`
--- @param photo LrPhoto
--- @return boolean
function M.assetIsCurrent(index, photo)
    local entries = M.entries(index, photo)
    if #entries == 0 then
        return false
    end
    for _, entry in ipairs(entries) do
        if entry.publishedPhoto:getEditedFlag() then
            -- A collection is waiting to republish this photo, so its asset is stale.
            return false
        end
    end
    return true
end

--- The collections holding an identifier other than the one the photo now has.
--- @param index table An index from `buildIndex`
--- @param photo LrPhoto
--- @param identifier string The asset the photo now has
--- @param excludeLocalId number|nil Collection Lightroom has already updated itself
--- @return table Array of index entries
function M.staleEntries(index, photo, identifier, excludeLocalId)
    local stale = {}
    for _, entry in ipairs(M.entries(index, photo)) do
        if entry.collection.localIdentifier ~= excludeLocalId
            and entry.remoteId ~= identifier then
            table.insert(stale, entry)
        end
    end
    return stale
end

--- Every asset the plugin holds for this photo apart from the one it now has.
---
--- Both the identifier on the photo and the identifiers on its collections are read, so a
--- publish clears up assets left by a collection that had drifted onto its own copy as well
--- as the version it has just replaced.
---
--- @param index table An index from `buildIndex`
--- @param photo LrPhoto
--- @param identifier string|nil The asset the photo now has, which is kept
--- @return table Array of Apple Photos identifiers
function M.supersededAssets(index, photo, identifier)
    local superseded = {}
    local seen = {}

    local function consider(remoteId)
        if not remoteId or remoteId == '' or remoteId == identifier or seen[remoteId] then
            return
        end
        seen[remoteId] = true

        local holder = index and index.byAsset[remoteId]
        if holder then
            for key in pairs(holder.keys) do
                if key ~= photo.localIdentifier then
                    -- Another photo publishes this asset, so it is not ours to delete.
                    logger:info('Leaving ' .. remoteId .. ', another photo publishes it')
                    return
                end
            end
        end

        table.insert(superseded, remoteId)
    end

    consider(M.assetOf(index, photo))
    for _, entry in ipairs(M.entries(index, photo)) do
        consider(entry.remoteId)
    end

    return superseded
end

--- Whether a collection is the only thing that names a copy of a photo others still publish.
---
--- True for a collection that had drifted onto a copy of its own. Once the photo leaves it,
--- nothing in the catalog leads to that copy any more.
---
--- @param index table An index from `buildIndex`
--- @param photo LrPhoto The photo, which other collections publish
--- @param remoteId string The copy the collection names
--- @param localId number The collection's local identifier
--- @return boolean
function M.isOnlyNamedBy(index, photo, remoteId, localId)
    if remoteId == M.assetOf(index, photo) then
        return false
    end
    local holder = index.byAsset[remoteId]
    for key in pairs(holder and holder.keys or {}) do
        if key ~= photo.localIdentifier then
            return false
        end
    end
    for _, entry in ipairs(M.entries(index, photo)) do
        if entry.remoteId == remoteId and entry.collection.localIdentifier ~= localId then
            return false
        end
    end
    return true
end

--- Point collections at the asset their photo now has.
---
--- Replacing an asset leaves the other collections publishing the photo holding an
--- identifier for something that no longer exists. Removing the photo from one of those
--- would then fail, and republishing it would restore no album memberships.
---
--- @param catalog LrCatalog The active catalog
--- @param repoints table Array of {publishedPhoto, identifier, url, name, needsPublish}
--- @return number How many collections were updated
function M.syncIdentifiers(catalog, repoints)
    if #repoints == 0 then
        return 0
    end

    for _, repoint in ipairs(repoints) do
        Trace.log('repoint', function()
            return {
                photo = repoint.publishedPhoto:getPhoto().localIdentifier,
                collection = repoint.name,
                from = repoint.publishedPhoto:getRemoteId(),
                to = repoint.identifier,
                needsPublish = repoint.needsPublish,
            }
        end)
    end

    -- The ordinary gate, despite the SDK reference saying setRemoteId may be called from
    -- withPrivateWriteAccessDo. Lightroom rejects that with "setRemoteIdForRemotePhoto: must
    -- be called from within a withWriteAccessDo block". Clearing the edited flag in the same
    -- transaction undoes any dirtying this causes, which is the point of doing it here.
    --
    -- One transaction for the whole batch: a republish of a large collection would otherwise
    -- open one per photo and bury everything else on the undo stack.
    Catalog.write(catalog, 'Update Photos identifiers', function()
        for _, repoint in ipairs(repoints) do
            repoint.publishedPhoto:setRemoteId(repoint.identifier)
            if repoint.url then
                repoint.publishedPhoto:setRemoteUrl(repoint.url)
            end
            -- These collections now reference the asset that was just published, and their
            -- albums already hold it because membership was restored onto it. They are
            -- current, so clear the flag the replacement set on the photo rather than
            -- leaving them asking to republish work that is already done. The exception is a
            -- collection whose album did not get the asset: publishing is what files it there.
            repoint.publishedPhoto:setEditedFlag(repoint.needsPublish == true)
        end
    end)

    return #repoints
end

--- Mark published photos as needing to be republished.
---
--- For a photo whose asset has been deleted in Photos. Every collection publishing it still
--- names that asset, and an unmarked one vouches for it, so the next publish would skip the
--- render and fail in the same way for as long as the user kept trying.
---
--- @param catalog LrCatalog The active catalog
--- @param publishedPhotos table Array of LrPublishedPhoto
--- @return number How many were marked
function M.markForRepublish(catalog, publishedPhotos)
    if #publishedPhotos == 0 then
        return 0
    end
    Catalog.write(catalog, 'Mark photos to republish', function()
        for _, publishedPhoto in ipairs(publishedPhotos) do
            publishedPhoto:setEditedFlag(true)
        end
    end)
    return #publishedPhotos
end

--- Name the collections a batch of re-points touched, with a count each.
--- One line however many photos moved, which a line per photo would not be.
--- @param repoints table Array of {name}
--- @return string
function M.describeRepoints(repoints)
    local counts = {}
    local order = {}
    for _, repoint in ipairs(repoints) do
        if not counts[repoint.name] then
            counts[repoint.name] = 0
            table.insert(order, repoint.name)
        end
        counts[repoint.name] = counts[repoint.name] + 1
    end

    local parts = {}
    for _, name in ipairs(order) do
        table.insert(parts, name .. ': ' .. counts[name])
    end
    return table.concat(parts, ', ')
end

--- The album UUID for a deep link, with the trailing PhotoKit suffix removed.
--- @param remoteId string|nil An album's local identifier
--- @return string|nil The UUID portion
function M.albumUuid(remoteId)
    if not remoteId or remoteId == '' then
        return nil
    end
    return remoteId:match('^[^/]+') or remoteId
end

--- How many photos are offered as evidence of which library Photos is on.
local WITNESS_PHOTOS = 100

--- Up to `limit` items spread evenly through a list.
---
--- Not its first few, so that whatever those have in common, such as having been cleared out
--- of Photos together, does not decide the answer.
---
--- @param list table An array
--- @param limit number The most to take
--- @return table Array of the items picked, in order
local function spread(list, limit)
    local count = math.min(limit, #list)
    local picked = {}
    for i = 1, count do
        picked[i] = list[math.floor((i - 1) * #list / count) + 1]
    end
    return picked
end

--- Check that Photos is on the library this catalog has been publishing to.
---
--- On another library everything published is missing, which is also what it looks like when it
--- was deleted. Taken for that, a publish leaves the real copies behind and imports new ones, a
--- removal counts as done while the photo is still there, and an album made again replaces the
--- collection's record of its real one.
---
--- Which library this is, is a question about the library, so it is answered from the whole
--- catalog: an even share of photos from every collection, spread through each one. The
--- helper wants half of them. One is not enough, since a single publish made on the wrong
--- library leaves a photo there, and albums are no evidence at all, being what is deleted in
--- the right library and made again in the wrong one.
---
--- @param index table An index from `buildIndex`
--- @return table The helper's result: success when Photos holds enough of the sample, or
---     when no photo has been published yet
function M.recognizeLibrary(index)
    local lists = {}
    for _, assets in ipairs(index.assets) do
        if #assets > 0 then
            table.insert(lists, assets)
        end
    end

    local sample, seen = {}, {}
    local share = #lists > 0 and math.ceil(WITNESS_PHOTOS / #lists) or 0
    for _, assets in ipairs(lists) do
        for _, identifier in ipairs(spread(assets, share)) do
            if not seen[identifier] and #sample < WITNESS_PHOTOS then
                seen[identifier] = true
                table.insert(sample, identifier)
            end
        end
    end

    return Importer.recognizeLibrary(sample)
end

--- Whether Photos is on the library the catalog publishes to, asked once per run.
--- @param run table State shared by the collections of one reconcile run
--- @param index table An index from `buildIndex`
--- @return table A helper result
local function recognizeOnce(run, index)
    if run.recognized == nil then
        run.recognized = M.recognizeLibrary(index)
    end
    return run.recognized
end

--- Whether a missing album may be made again, asked before each one that would be.
---
--- The library is asked about once per run. When the catalog at large is not in it, the
--- photos that go in this album still may be, which is as good a reason to make it here: a
--- catalog that Photos has mostly been emptied of should not keep a healthy collection from
--- getting its album back.
---
--- @param run table State shared by the collections of one reconcile run
--- @param index table An index from `buildIndex`
--- @param identifiers table The assets this collection's album should hold
--- @return table A helper result: success to go ahead, anything else to give back as it is
local function mayRemakeAlbum(run, index, identifiers)
    local recognized = recognizeOnce(run, index)
    if not Importer.isLibraryUnrecognized(recognized) or #identifiers == 0 then
        return recognized
    end
    return Importer.recognizeLibrary(spread(identifiers, WITNESS_PHOTOS))
end

--- The assets an album should hold, one for each photo Photos still has a copy of.
local function wantedAssets(places)
    local identifiers = {}
    for _, place in ipairs(places) do
        if place.identifier then
            table.insert(identifiers, place.identifier)
        end
    end
    return identifiers
end

--- Set an album to its photos' assets, using another copy for a photo whose own is gone.
---
--- A photo can name an asset that was deleted in Photos while a collection still names an
--- older copy that is there. That copy is then the only one, and the only record of the
--- photo's albums and favorite status, so it takes the place of the missing one. Asking for
--- it is also what finds out whether Photos has it.
---
--- @param albumIdentifier string The album to fill
--- @param places table Array of {photo, identifier, others, lost}, changed in place: a photo
---   with no copy left loses its identifier
--- @return table The helper's result
local function fillAlbum(albumIdentifier, places)
    while true do
        local result = Importer.syncAlbum(albumIdentifier, wantedAssets(places))
        if result.status ~= Importer.STATUS_SUCCESS then
            return result
        end

        local missing = {}
        for _, identifier in ipairs(result.missing or {}) do
            missing[identifier] = true
        end
        local askAgain = false
        for _, place in ipairs(places) do
            if place.identifier and missing[place.identifier] then
                place.lost[place.identifier] = true
                place.identifier = table.remove(place.others, 1)
                askAgain = askAgain or place.identifier ~= nil
            end
        end
        if not askAgain then
            return result
        end
    end
end

--- Bring a collection's album, and the identifiers of everything in it, back in line.
---
--- The repair path for drift Lightroom will never mention: an album edited in Photos, an
--- album created for a collection whose photos were published before album sync existed, and
--- a collection still naming an asset its photo has moved on from. Membership comes from the
--- photos rather than from this collection's own identifiers, so a collection that had
--- drifted onto its own copy is brought back in line rather than having the drift confirmed.
---
--- Re-pointing is not limited to this collection. The copy being dropped is about to be
--- deleted, and leaving a sibling collection holding it would turn one kind of drift into
--- another. Those copies are deleted for the same reason publishing deletes them: nothing
--- publishes them any more, so nothing would ever be able to name them again.
---
--- @param collection LrPublishedCollection The collection to reconcile
--- @param run table|nil State shared by the collections of one reconcile run, so that the
---     library is only asked about once. Left out, each call asks for itself. `missing` comes
---     back holding the photos marked to republish because Photos no longer had them, keyed by
---     `localIdentifier`, since more than one collection can publish the same one.
--- @return table Result from the helper, plus skipped, adopted, repointed, recreated and deleted
function M.reconcile(collection, run)
    run = run or {}
    if M.isDefaultCollection(collection) then
        -- No album, so nothing to reconcile against.
        logger:info('Skipping ' .. collection:getName() .. ', the default collection has no album')
        return { status = Importer.STATUS_SUCCESS, skipped = true }
    end

    local name = collection:getName()
    local catalog = collection.catalog
    local index = M.buildIndex(catalog)

    -- Each photo with the asset it goes into the album as. `others` are the copies its
    -- collections name in place of that one, and `lost` the ones Photos turned out not to have.
    local places = {}
    for _, publishedPhoto in ipairs(collection:getPublishedPhotos()) do
        local photo = publishedPhoto:getPhoto()
        local rowId = publishedPhoto:getRemoteId()
        local identifier = M.assetOf(index, photo)
        Trace.log('reconcile.photo', function()
            return {
                collection = name,
                photo = photo.localIdentifier,
                asset = identifier,
                named = rowId,
                edited = publishedPhoto:getEditedFlag(),
            }
        end)

        if not identifier and rowId and rowId ~= '' then
            -- Published before the asset moved onto the photo, or holding only its master's, so
            -- go by what the row holds.
            identifier = rowId
        end

        if identifier then
            table.insert(places, {
                photo = photo,
                identifier = identifier,
                others = M.supersededAssets(index, photo, identifier),
                lost = {},
            })
        end
    end

    local recreated = false

    --- Write to the catalog. One that fails is this collection's failure and no reason to stop
    --- the ones after it, so it is handed back in place of being raised.
    --- @param consequence string What the user is left with when it fails
    --- @return table|nil A result to give back, or nil when it was written
    local function failedWrite(consequence, fn, ...)
        local ok, err = LrTasks.pcall(fn, ...)
        if ok then
            return nil
        end
        return {
            status = 'error',
            errorCode = 'CATALOG_WRITE_FAILED',
            errorMessage = tostring(err) .. ' ' .. consequence,
            recreated = recreated,
        }
    end

    --- Make the album and record it on the collection.
    --- @return table The helper's result, with the identifier on success
    local function createAlbum()
        local ensured = Importer.ensureAlbum(name, nil)
        if ensured.status ~= Importer.STATUS_SUCCESS then
            return ensured
        end
        logger:info('Made an album for ' .. name .. ' -> ' .. tostring(ensured.identifier))
        -- Nothing would know of the album if it could not be recorded, and the next publish or
        -- reconcile makes another, so the user is told to clear this one away.
        return failedWrite('Photos has a new, empty album called "' .. name .. '" that Lightroom '
                .. 'could not take note of. Delete it in Photos, then reconcile again.',
            Catalog.write, catalog, 'Record Photos album', function()
                collection:setRemoteId(ensured.identifier)
            end) or ensured
    end

    local albumIdentifier = collection:getRemoteId()
    if not albumIdentifier or albumIdentifier == '' then
        -- Never published, so there is no album to reconcile against yet.
        local ensured = createAlbum()
        if ensured.status ~= Importer.STATUS_SUCCESS then
            return ensured
        end
        albumIdentifier = ensured.identifier
    end

    logger:info('Reconciling ' .. name .. ' (' .. #places .. ' photos)')
    local result = fillAlbum(albumIdentifier, places)
    if Importer.isAlbumMissing(result) then
        -- Deleted in Photos, unless Photos is on another library, where every album is
        -- missing and a new one would take the real one's place in the catalog.
        local allowed = mayRemakeAlbum(run, index, wantedAssets(places))
        if allowed.status ~= Importer.STATUS_SUCCESS then
            return allowed
        end

        -- The collection is still here, so its album should be too.
        logger:info('The album for ' .. name .. ' was deleted in Photos, making another')
        local ensured = createAlbum()
        if ensured.status ~= Importer.STATUS_SUCCESS then
            return ensured
        end
        albumIdentifier = ensured.identifier
        result = fillAlbum(albumIdentifier, places)
        recreated = true
    end
    if result.status ~= Importer.STATUS_SUCCESS then
        -- The new album is in Photos whether or not it could be filled.
        result.recreated = recreated
        return result
    end

    -- An album being there does not prove this is the right library: one publish made while
    -- Photos was on another leaves an album there, with nearly all of its photos missing. Taking
    -- those for deleted would have the whole collection published again.
    if (#places - #wantedAssets(places)) * 2 > #places then
        local recognized = recognizeOnce(run, index)
        if recognized.status ~= Importer.STATUS_SUCCESS then
            return { status = recognized.status, errorCode = recognized.errorCode,
                errorMessage = recognized.errorMessage, recreated = recreated }
        end
    end

    -- Decided only now, because which copy a photo has depends on what Photos had.
    local adoptions, repoints, superseded, republish = {}, {}, {}, {}
    local seen, missing = {}, {}
    for _, place in ipairs(places) do
        local photo = place.photo
        local isMissing = next(place.lost) ~= nil
        if isMissing then
            -- Every collection publishing it asks to, since what Photos has is an older copy or
            -- nothing at all, and one left unmarked would vouch for it.
            for _, entry in ipairs(M.entries(index, photo)) do
                if not entry.publishedPhoto:getEditedFlag() then
                    table.insert(republish, entry.publishedPhoto)
                end
            end
            table.insert(missing, photo.localIdentifier)
        end

        -- With no copy left there is nothing to put in place of what the catalog has.
        if place.identifier then
            if Assets.recorded(photo) ~= place.identifier then
                table.insert(adoptions, { photo = photo, identifier = place.identifier })
            end
            for _, entry in ipairs(M.staleEntries(index, photo, place.identifier, nil)) do
                -- A copy that was not looked for stays named by its collection. The next publish
                -- replaces it like any other, and until then something can still find it.
                if not isMissing or place.lost[entry.remoteId] then
                    table.insert(repoints, {
                        publishedPhoto = entry.publishedPhoto,
                        identifier = place.identifier,
                        name = entry.collection:getName(),
                        -- Nothing is published here, so an edit still waiting to be stays waiting.
                        needsPublish = isMissing or entry.publishedPhoto:getEditedFlag(),
                    })
                end
            end
        end

        if not isMissing then
            for _, remoteId in ipairs(place.others) do
                if not seen[remoteId] then
                    seen[remoteId] = true
                    table.insert(superseded, remoteId)
                end
            end
        end
    end
    Trace.log('reconcile.collection', {
        collection = name,
        album = albumIdentifier,
        adoptions = #adoptions,
        repoints = #repoints,
        republish = #republish,
        missing = missing,
        superseded = superseded,
    })

    -- First of the writes. A photo re-pointed at an older copy without being marked would look
    -- up to date, and nothing would notice afterwards.
    if #republish > 0 then
        local failed = failedWrite('Some of its photos are no longer in Photos, and Lightroom '
            .. 'could not mark them to publish again. Reconcile again.',
            M.markForRepublish, catalog, republish)
        if failed then
            return failed
        end
    end
    if #missing > 0 then
        logger:info('Photos no longer had the current copy of ' .. #missing
            .. ' photos in ' .. name .. ', so they are marked to republish')
        run.missing = run.missing or {}
        for _, key in ipairs(missing) do
            run.missing[key] = true
        end
    end

    -- Only once the album is right. Re-pointing drops the last reference to a superseded
    -- copy, so failing after it would leave that copy with nothing able to name it.
    local consequence = 'The album is up to date, but Lightroom could not take note of which '
        .. 'copies its photos use. Reconcile again.'
    if #adoptions > 0 then
        local failed = failedWrite(consequence, Assets.record, catalog, adoptions)
        if failed then
            return failed
        end
        logger:info('Took ' .. #adoptions .. ' identifiers from collections onto photos')
    end
    if #repoints > 0 then
        for _, repoint in ipairs(repoints) do
            repoint.url = M.assetUrl(albumIdentifier, repoint.identifier)
        end
        local failed = failedWrite(consequence, M.syncIdentifiers, catalog, repoints)
        if failed then
            return failed
        end
        logger:info('Re-pointed ' .. #repoints .. ' photos (' .. M.describeRepoints(repoints) .. ')')
    end

    result.adopted = #adoptions
    result.repointed = #repoints
    -- Reported so the caller can say so, since an album coming back should not be a surprise.
    result.recreated = recreated

    -- Last, and only once the album is right: a failure before this point leaves assets that
    -- something can still be pointed back at.
    if #superseded > 0 then
        local deleted = Leftovers.delete(catalog, index, superseded)
        if deleted.status ~= Importer.STATUS_SUCCESS then
            deleted.recreated = recreated
            return deleted
        end
        result.deleted = deleted.deletedCount
    end

    return result
end

return M
