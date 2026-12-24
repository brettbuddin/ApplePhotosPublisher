-- Run from the repository root. No Lightroom or Photos access is required.
--
-- Runs whole publishes and the reconcile menu action through the plugin's own code, with
-- stand-ins for Lightroom, the launched helper and the Photos library. The helper stand-in
-- reads the manifest the plugin wrote and answers in the helper's XML, so the format the two
-- share is covered from this side too.

local ROOT = 'ApplePhotosPublisher.lrplugin/'
local modules = {}
function import(name) return assert(modules[name], name) end
_PLUGIN = { id = 'org.buddin.lrphotossync', path = '/plugin' }

local catalog
local dialogs = {}
local dialogText
local confirmAnswer = 'ok'
modules.LrApplication = { activeCatalog = function() return catalog end }
modules.LrDialogs = { message = function(title, text)
    table.insert(dialogs, title)
    dialogText = text
end, confirm = function(title)
    table.insert(dialogs, title)
    return confirmAnswer
end }
modules.LrErrors = { throwUserError = function(message) error(message, 0) end }
modules.LrTasks = { pcall = pcall, startAsyncTask = function(fn) fn() end }
modules.LrFunctionContext = { callWithContext = function(_, fn) fn() end }
modules.LrFileUtils = { delete = os.remove }
modules.LrDate = { currentTime = function() return 'publish-tests' end }
modules.LrPathUtils = {
    child = function(parent, child) return parent .. '/' .. child end,
    getStandardFilePath = function() return '/tmp' end,
}

-- Enough of LrXml for the flat documents exchanged here. Element text and attribute values
-- in these tests never need escaping.
local function parseXml(text)
    local root
    local stack = {}
    for close, name, attributes, body in text:gmatch('<(/?)([%w]+)([^>]*)>([^<]*)') do
        if close == '/' then
            table.remove(stack)
        else
            local node = { children = {}, attrs = {} }
            for key, value in attributes:gmatch('(%w+)="([^"]*)"') do
                node.attrs[key] = { value = value }
            end
            function node:name() return name end
            function node:type() return 'element' end
            function node:text() return body end
            function node:attributes() return self.attrs end
            function node:childCount() return #self.children end
            function node:childAtIndex(i) return self.children[i] end
            if #stack > 0 then table.insert(stack[#stack].children, node) else root = node end
            table.insert(stack, node)
        end
    end
    return root
end
modules.LrXml = {
    parseXml = parseXml,
    createXmlBuilder = function()
        local parts, stack, builder = {}, {}, {}
        function builder:beginBlock(name)
            table.insert(stack, name)
            table.insert(parts, '<' .. name .. '>')
        end
        function builder:endBlock() table.insert(parts, '</' .. table.remove(stack) .. '>') end
        function builder:tag(name, value)
            table.insert(parts, '<' .. name .. '>' .. value .. '</' .. name .. '>')
        end
        function builder:serialize() return table.concat(parts) end
        return builder
    end,
}

-- The Photos library, and the helper that works on it.
local library = {}
local commands = {}
local albums = {}
local imported = 0
local restoreFailure = '' -- extra XML on each imported photo's result
local crashAfter -- how many photos the helper imports before dying
local deleteFailure -- error code deletions fail with

local function childText(node, name)
    for _, child in ipairs(node.children) do
        if child:name() == name then return child:text() end
    end
    return nil
end

local function readFile(path)
    local file = assert(io.open(path, 'r'))
    local content = file:read('*a')
    file:close()
    return content
end

local function runImport(manifestPath, journalPath)
    local journal = assert(io.open(journalPath, 'w'))
    local crashed = false
    local file = assert(io.open(manifestPath, 'r'))
    local manifest = parseXml(file:read('*a'))
    file:close()
    local results = {}
    for _, block in ipairs(manifest.children) do
        for _, photo in ipairs(block:name() == 'photos' and block.children or {}) do
            local reuse = childText(photo, 'reuseIdentifier')
            local path = childText(photo, 'path')
            local body
            if crashAfter == 0 then
                crashed = true
                break
            end
            crashAfter = crashAfter and crashAfter - 1
            if reuse and not library[reuse] then
                body = '<status>error</status><errorCode>REUSE_MISSING</errorCode>'
            else
                local identifier = reuse
                if not reuse then
                    imported = imported + 1
                    identifier = 'imported-' .. imported
                    library[identifier] = true
                    journal:write(identifier .. '\n')
                end
                body = '<status>success</status><localIdentifier>' .. identifier
                    .. '</localIdentifier><url>photos:x</url>' .. (reuse and '' or restoreFailure)
            end
            table.insert(results, '<result id="' .. childText(photo, 'id') .. '" path="'
                .. (path or '') .. '">' .. body .. '</result>')
        end
    end
    if crashed then journal:write('cut-sho') end
    journal:close()
    if crashed then return nil end
    return '<batchImportResult><status>success</status><results>' .. table.concat(results)
        .. '</results></batchImportResult>'
end

local modulesByPath = {}
modulesByPath['lib/Logger'] = { info = function() end, error = function() end }
modulesByPath['lib/Shell'] = {
    executeAppWithOutput = function(_, arguments)
        -- Record the listed assets in place of the file that holds them.
        local assets = {}
        local shown = table.concat(arguments, ' ')
        if arguments[#arguments - 1] == '--assets-from' then
            assets = {}
            for id in readFile(arguments[#arguments]):gmatch('[^\n]+') do table.insert(assets, id) end
            shown = table.concat(arguments, ' ', 1, #arguments - 2)
            if #assets > 0 then shown = shown .. ' ' .. table.concat(assets, ' ') end
        end
        table.insert(commands, shown)
        local xml
        if arguments[1] == 'import' then
            xml = runImport(arguments[3], arguments[5])
            if not xml then
                return 0, '', '', { state = 'signaled', signal = 6, rawStatus = 6 }
            end
        elseif arguments[1] == 'delete' and deleteFailure then
            xml = '<deleteResult><status>error</status><errorCode>' .. deleteFailure
                .. '</errorCode></deleteResult>'
        elseif arguments[1] == 'delete' then
            for _, id in ipairs(assets) do library[id] = nil end
            xml = '<deleteResult><status>success</status></deleteResult>'
        elseif arguments[2] ~= 'ensure' and albums[arguments[4]] == false then
            xml = '<collectionResult><status>error</status><errorCode>ALBUM_NOT_FOUND</errorCode>'
                .. '</collectionResult>'
        elseif arguments[2] ~= 'ensure' and albums[arguments[4]] == 'broken' then
            xml = '<collectionResult><status>error</status><errorCode>COLLECTION_FAILED</errorCode>'
                .. '</collectionResult>'
        else
            xml = '<collectionResult><status>success</status><identifier>made-album</identifier>'
                .. '</collectionResult>'
        end
        return 0, xml, '', { state = 'exited', exitCode = 0, rawStatus = 0 }
    end,
}
package.loaded.PluginModuleLoader = function(name)
    if not modulesByPath[name] then modulesByPath[name] = dofile(ROOT .. name .. '.lua') end
    return modulesByPath[name]
end

local provider = dofile(ROOT .. 'PhotosServiceProvider.lua')
local Assets = modulesByPath['lib/Assets']

-- Stand-ins for the SDK objects.

local nextId = 0
local function newId()
    nextId = nextId + 1
    return nextId
end

local function newPhoto(identifier)
    local photo = { localIdentifier = newId(), properties = { photosLocalIdentifier = identifier } }
    function photo:getFormattedMetadata() return 'IMG_' .. self.localIdentifier end
    function photo:getPropertyForPlugin(_, key) return self.properties[key] end
    function photo:setPropertyForPlugin(_, key, value) self.properties[key] = value end
    return photo
end

local function newPublishedPhoto(photo, remoteId)
    local published = { remoteId = remoteId, edited = false }
    function published:getPhoto() return photo end
    function published:getRemoteId() return self.remoteId end
    function published:setRemoteId(value) self.remoteId = value end
    function published:setRemoteUrl() end
    function published:getEditedFlag() return self.edited end
    function published:setEditedFlag(value) self.edited = value end
    return published
end

local function newCollection(name, publishedPhotos, remoteId)
    local collection = { localIdentifier = newId(), remoteId = remoteId }
    function collection:type() return 'LrPublishedCollection' end
    function collection:getName() return name end
    function collection:getPublishedPhotos() return publishedPhotos end
    function collection:getRemoteId() return self.remoteId end
    function collection:setRemoteId(value) self.remoteId = value end
    function collection:getCollectionInfoSummary() return { isDefaultCollection = false } end
    return collection
end

local function newCatalog(collections, activeSources)
    catalog = {}
    function catalog:getPublishServices(id)
        assert(id == _PLUGIN.id)
        return { { getChildCollections = function() return collections end } }
    end
    function catalog:getPublishedCollectionByLocalIdentifier(id)
        for _, collection in ipairs(collections) do
            if collection.localIdentifier == id then return collection end
        end
    end
    function catalog:getPropertyForPlugin(_, key) return self[key] end
    function catalog:setPropertyForPlugin(_, key, value) self[key] = value end
    function catalog:getActiveSources() return activeSources or {} end
    function catalog:withWriteAccessDo(_, fn) fn() end
    function catalog:withPrivateWriteAccessDo(fn) fn() end
    for _, collection in ipairs(collections) do collection.catalog = catalog end
    commands = {}
end

--- Publish photos to a collection, every one of them rendering to the same path.
local function publish(collection, photos)
    local renditions = {}
    for _, photo in ipairs(photos) do
        local rendition = { photo = photo, destinationPath = '/tmp/IMG_0001.jpg' }
        function rendition:skipRender() self.skipped = true end
        function rendition:waitForRender()
            assert(not self.skipped)
            return true, self.destinationPath
        end
        function rendition:recordPublishedPhotoId(value) self.recorded = value end
        function rendition:recordPublishedPhotoUrl() end
        function rendition:uploadFailed(message) self.failure = message end
        table.insert(renditions, rendition)
    end
    local session = {
        countRenditions = function() return #renditions end,
        renditions = function() return ipairs(renditions) end,
    }
    provider.processRenderedPhotos(nil, {
        exportSession = session,
        publishedCollection = collection,
        publishedCollectionInfo = { name = collection:getName() },
        renditions = function() return ipairs(renditions) end,
        configureProgress = function()
            return {
                isCanceled = function() return false end,
                setCaption = function() end,
                setPortionComplete = function() end,
                done = function() end,
            }
        end,
    })
    return renditions
end

-- Two photos sharing a path have to keep their own assets. Matching results on the path gave
-- both of them the second one's, and deleted the first one's as a leftover.
library = { ['asset-a'] = true, ['asset-b'] = true }
local a, b = newPhoto('asset-a'), newPhoto('asset-b')
local source = newCollection('Source',
    { newPublishedPhoto(a, 'asset-a'), newPublishedPhoto(b, 'asset-b') }, 'source-album')
local target = newCollection('Target', {}, 'target-album')
newCatalog({ source, target })
local reused = publish(target, { a, b })
assert(reused[1].skipped and reused[2].skipped)
assert(reused[1].recorded == 'asset-a', 'the first photo took ' .. tostring(reused[1].recorded))
assert(reused[2].recorded == 'asset-b')
assert(Assets.identifier(a) == 'asset-a' and Assets.identifier(b) == 'asset-b')
assert(library['asset-a'] and library['asset-b'], 'nothing was replaced, so nothing goes')
assert(#commands == 1, 'there should be nothing to delete')

-- The same for photos that are rendered.
local c, d = newPhoto(), newPhoto()
newCatalog({ target })
local rendered = publish(target, { c, d })
assert(rendered[1].recorded and rendered[2].recorded)
assert(rendered[1].recorded ~= rendered[2].recorded)
assert(Assets.identifier(c) == rendered[1].recorded and Assets.identifier(d) == rendered[2].recorded)
print('PASS: photos sharing a path keep their own assets')

-- A photo deleted in Photos fails the publish that hoped to reuse it, and the next one has to
-- import it. The first collection still names the dead asset, and used to offer it every time.
library = {}
local gone = newPhoto('deleted')
local inFirst = newPublishedPhoto(gone, 'deleted')
local first = newCollection('First', { inFirst }, 'first-album')
local second = newCollection('Second', {}, 'second-album')
newCatalog({ first, second })
local attempt = publish(second, { gone })[1]
assert(attempt.skipped and attempt.failure)
assert(Assets.identifier(gone) == nil)
assert(inFirst.edited, 'the first collection has lost its copy too, so it needs republishing')
attempt = publish(second, { gone })[1]
assert(not attempt.skipped and not attempt.failure, 'the second publish should import the photo')
assert(library[attempt.recorded])
assert(inFirst.remoteId == attempt.recorded)
-- The dead asset had no memberships to pass on, so the first album is still missing the photo
-- and has to keep asking to publish it.
assert(inFirst.edited, 'the first album does not hold the new asset yet')
attempt = publish(first, { gone })[1]
assert(not attempt.failure and library[attempt.recorded])

-- An ordinary republish passes memberships on, so there the flag is cleared.
local usual = newPhoto('usual')
library['usual'] = true
local usualFirst, usualSecond = newPublishedPhoto(usual, 'usual'), newPublishedPhoto(usual, 'usual')
usualFirst.edited, usualSecond.edited = true, true
local third = newCollection('Third', { usualFirst }, 'third-album')
newCatalog({ third, newCollection('Fourth', { usualSecond }, 'fourth-album') })
attempt = publish(third, { usual })[1]
assert(usualSecond.remoteId == attempt.recorded and not usualSecond.edited)
print('PASS: a photo deleted in Photos imports again on the next publish')

-- Reconcile only touches this plugin's collections, whatever is selected in the panel.
local flickrPhoto = newPhoto()
local flickr = newCollection('Flickr', { newPublishedPhoto(flickrPhoto, '53219998') })
local mine = newCollection('Mine', {}, 'mine-album')
local other = newCollection('Other', {}, 'other-album')
newCatalog({ mine, other }, { 'a string source', flickr, mine })
flickr.catalog = catalog
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(flickr.remoteId == nil, 'another plugin\'s collection must not be given an album')
assert(Assets.identifier(flickrPhoto) == nil, 'nor its identifiers taken for ones from Photos')
assert(table.concat(commands, '|') == 'album sync --identifier mine-album', table.concat(commands, '|'))
assert(dialogs[#dialogs] == 'Albums reconciled')

-- With none of ours selected it does what it does with nothing selected.
newCatalog({ mine, other }, { flickr })
flickr.catalog = catalog
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(flickr.remoteId == nil and Assets.identifier(flickrPhoto) == nil)
assert(#commands == 2, table.concat(commands, '|'))
print('PASS: reconcile leaves other plugins\' collections alone')

-- An album deleted in Photos must not leave its collection stuck. `false` is a deleted album.
albums = { ['deleted-album'] = false }
library = { both = true }
local both = newPhoto('both')
local lost = newCollection('Lost', { newPublishedPhoto(both, 'both') }, 'deleted-album')
local kept = newCollection('Kept', { newPublishedPhoto(both, 'both') }, 'kept-album')
newCatalog({ lost, kept })
local acknowledged = {}
provider.deletePhotosFromPublishedCollection({}, { 'both' },
    function(id) table.insert(acknowledged, id) end, lost.localIdentifier)
assert(#acknowledged == 1 and library.both, 'the photo leaves the collection and stays in Photos')
provider.renamePublishedCollection({}, { remoteId = 'deleted-album', name = 'Found' })

commands = {}
local repaired = modulesByPath['lib/Albums'].reconcile(lost)
assert(repaired.status == 'success' and lost.remoteId == 'made-album')
assert(table.concat(commands, '|') == 'album sync --identifier deleted-album both'
    .. '|album ensure --name=Lost|album sync --identifier made-album both', table.concat(commands, '|'))

-- Any other failure is still a failure, and must leave a superseded copy something can name.
albums = { ['broken-album'] = 'broken' }
library = { current = true, older = true }
local drifted = newPhoto('current')
local driftedRow = newPublishedPhoto(drifted, 'older')
local broken = newCollection('Broken', { driftedRow }, 'broken-album')
newCatalog({ broken })
assert(modulesByPath['lib/Albums'].reconcile(broken).status == 'error')
assert(broken.remoteId == 'broken-album')
assert(driftedRow.remoteId == 'older', 'the older copy would be stranded')
assert(not pcall(provider.renamePublishedCollection, {}, { remoteId = 'broken-album', name = 'X' }))
albums = {}
assert(modulesByPath['lib/Albums'].reconcile(broken).status == 'success')
assert(driftedRow.remoteId == 'current' and not library.older)
print('PASS: an album deleted in Photos is made again, and failures strand nothing')

-- An album or favorite that did not reach the new copy is only recorded by the old one, so the
-- old one stays and the user is told.
library = { old = true, drift = true }
local trip = newPhoto('old')
local tripRow, otherRow = newPublishedPhoto(trip, 'old'), newPublishedPhoto(trip, 'drift')
local plainRow = newPublishedPhoto(trip, 'old')
tripRow.edited, otherRow.edited, plainRow.edited = true, true, true
local tripCollection = newCollection('Trip', { tripRow }, 'trip-album')
newCatalog({ tripCollection, newCollection('Best', { otherRow }, 'best-album/L0/040'),
    newCollection('Plain', { plainRow }, 'plain-album') })
restoreFailure = '<favoriteFailed>true</favoriteFailed><albumsFailed><album>'
    .. '<identifier>best-album/L0/040</identifier><title>Best</title></album></albumsFailed>'
dialogs = {}
attempt = publish(tripCollection, { trip })[1]
assert(not attempt.failure and Assets.identifier(trip) == attempt.recorded)
assert(library.old, 'the old copy is the only record of what was lost')
assert(not library.drift, 'a copy nothing was read from still goes')
assert(#dialogs == 1 and dialogs[1] == 'Some albums or favorites were not restored')
assert(dialogText:find('IMG_' .. trip.localIdentifier .. ': album "Best", favorite', 1, true), dialogText)
assert(otherRow.edited, 'publishing Best is what puts the photo in its album')
assert(not plainRow.edited, 'the album that did take it has nothing to publish')
restoreFailure = ''
print('PASS: an old copy is kept when its albums or favorite were not restored')

-- A copy whose deletion is refused is offered again, not forgotten.
library = { one = true, two = true }
local p1, p2 = newPhoto('one'), newPhoto('two')
local row1, row2 = newPublishedPhoto(p1, 'one'), newPublishedPhoto(p2, 'two')
row1.edited, row2.edited = true, true
local pair = newCollection('Pair', { row1, row2 }, 'pair-album')
newCatalog({ pair })
dialogs = {}
deleteFailure = 'USER_CANCELLED'
row1.remoteId = publish(pair, { p1 })[1].recorded
assert(library.one and catalog.leftoverCopies == 'one')
assert(#dialogs == 0, 'the user knows what they refused')
deleteFailure = 'DELETE_FAILED'
row2.remoteId = publish(pair, { p2 })[1].recorded
assert(library.two and catalog.leftoverCopies == 'two one', catalog.leftoverCopies)
assert(dialogs[1] == 'Old copies are still in Photos')
deleteFailure = nil

-- Undoing a publish makes a collection name an old copy again, which must then be left alone.
local newer = row2.remoteId
catalog.leftoverCopies = 'spare two'
library.spare, library.two = true, true
row2.remoteId = 'two'
modulesByPath['lib/Leftovers'].delete(catalog, modulesByPath['lib/Albums'].buildIndex(catalog), {})
assert(not library.spare and library.two and catalog.leftoverCopies == 'two')
row2.remoteId = newer
row1.edited = true
row1.remoteId = publish(pair, { p1 })[1].recorded
assert(not library.two and catalog.leftoverCopies == nil, 'the next publish clears it up')

-- Reconciling clears them up too, and says so when it cannot.
catalog.leftoverCopies, library.spare = 'spare', true
deleteFailure = 'USER_CANCELLED'
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(library.spare and dialogText:find('1 old copy is still in Photos', 1, true), dialogText)
deleteFailure = nil
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(not library.spare and catalog.leftoverCopies == nil)
print('PASS: a copy that could not be deleted is offered again')

-- A helper that dies partway has already added photos the plugin gets no results for. They are
-- cleared away, since the next publish imports the whole batch again.
library = { ['kept-version'] = true }
local n1, n2, n3 = newPhoto('kept-version'), newPhoto(), newPhoto()
local rowN1 = newPublishedPhoto(n1, 'kept-version')
rowN1.edited = true
local batch = newCollection('Batch', { rowN1 }, 'batch-album')
newCatalog({ batch })
crashAfter = 2
local crashedRun = publish(batch, { n1, n2, n3 })
crashAfter = nil
assert(crashedRun[1].failure and crashedRun[2].failure and crashedRun[3].failure)
assert(library['kept-version'] and Assets.identifier(n1) == 'kept-version')
local left = 0
for _ in pairs(library) do left = left + 1 end
assert(left == 1, 'the two half-published copies should be gone')

-- Refusing that deletion remembers them like any other old copy.
crashAfter, deleteFailure = 1, 'USER_CANCELLED'
publish(batch, { n2, n3 })
crashAfter, deleteFailure = nil, nil
assert(catalog.leftoverCopies == 'imported-' .. imported, catalog.leftoverCopies)
print('PASS: a crash partway through a publish leaves no duplicates')

-- Reconciling everything asks first, because it takes out photos added by hand.
library = { solo = true }
local solo = newPhoto('solo')
newCatalog({ newCollection('Solo', { newPublishedPhoto(solo, 'solo') }, 'solo-album') })
confirmAnswer = 'cancel'
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(#commands == 0)
confirmAnswer = 'ok'
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(table.concat(commands, '|') == 'album sync --identifier solo-album solo')

-- An edit that has not been published stays pending when reconcile re-links the photo.
library = { now = true, before = true }
local pending = newPhoto('now')
local pendingRow = newPublishedPhoto(pending, 'before')
pendingRow.edited = true
local pendingCollection = newCollection('Pending', { pendingRow }, 'pending-album')
newCatalog({ pendingCollection })
assert(modulesByPath['lib/Albums'].reconcile(pendingCollection).status == 'success')
assert(pendingRow.remoteId == 'now' and pendingRow.edited)
print('PASS: reconcile asks before doing everything and keeps pending edits')

-- A collection from before albums existed still takes its photos with it.
library = { early = true }
local early = newPhoto('early')
local oldStyle = newCollection('Old', { newPublishedPhoto(early, 'early') })
newCatalog({ oldStyle })
provider.deletePublishedCollection({}, { publishedCollection = oldStyle, photoIds = { 'early' } })
assert(not library.early and table.concat(commands, '|') == 'delete early', table.concat(commands, '|'))

-- Refusing the photos after the album has gone has to say that it has.
library = { late = true }
local late = newPhoto('late')
local newStyle = newCollection('New', { newPublishedPhoto(late, 'late') }, 'new-album')
newCatalog({ newStyle })
deleteFailure = 'USER_CANCELLED'
local fine, failure = pcall(provider.deletePublishedCollection, {},
    { publishedCollection = newStyle, remoteId = 'new-album', photoIds = { 'late' } })
deleteFailure = nil
assert(not fine and failure:find('The album was deleted, but its photos are still in Photos', 1, true))
print('PASS: deleting a collection handles a missing album and a refused deletion')
