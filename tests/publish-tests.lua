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

-- Lightroom's calls can yield, and one that does so inside a plain pcall raises "Yielding is
-- not allowed within a C or metamethod call". Only LrTasks.pcall may go around them. So every
-- stand-in for one counts as yielding, and the plugin's files are given a pcall that notices.
-- Noticed rather than only raised, since what raises inside a pcall is easily swallowed.
local insidePcall = 0
local badYields = {}
local function yields(what)
    if insidePcall > 0 then
        table.insert(badYields, what)
        error('Yielding is not allowed within a C or metamethod call', 0)
    end
end
--- Make every method of a stand-in one that yields.
local function yielding(name, object)
    for key, method in pairs(object) do
        if type(method) == 'function' then
            object[key] = function(...)
                yields(name .. ':' .. key)
                return method(...)
            end
        end
    end
    return object
end
local pluginGlobals = setmetatable({
    pcall = function(...)
        insidePcall = insidePcall + 1
        local results = { n = 0 }
        local function keep(...) results = { n = select('#', ...), ... } end
        keep(pcall(...))
        insidePcall = insidePcall - 1
        return (table.unpack or unpack)(results, 1, results.n)
    end,
}, { __index = _G, __newindex = _G })
local function dofile(path)
    if not setfenv then return assert(loadfile(path, 't', pluginGlobals))() end
    return setfenv(assert(loadfile(path)), pluginGlobals)()
end

local catalog
local dialogs = {}
local dialogText
local confirmAnswer = 'ok'
modules.LrApplication = { activeCatalog = function() return catalog end }
modules.LrDialogs = { message = function(title, text)
    table.insert(dialogs, title)
    dialogText = text
end, confirm = function(title, text)
    table.insert(dialogs, title)
    dialogText = text
    return confirmAnswer
end }
modules.LrErrors = {
    throwUserError = function(message) error(message, 0) end,
    throwCanceled = function() error('canceled', 0) end,
}
modules.LrTasks = { pcall = pcall, startAsyncTask = function(fn) fn() end }
modules.LrFunctionContext = { callWithContext = function(_, fn) fn() end }
modules.LrFileUtils = {
    delete = os.remove,
    -- As the SDK has it: the path as given unless a file is there, and then one beside it.
    chooseUniqueFileName = function(path)
        local candidate, n = path, 1
        while true do
            local file = io.open(candidate, 'r')
            if not file then return candidate end
            file:close()
            n = n + 1
            candidate = path:gsub('(%.[^./]*)$', '-' .. n .. '%1')
        end
    end,
}
modules.LrDate = { currentTime = function() return 1000 end }
modules.LrSystemInfo = { osVersion = function() return 'macOS' end }
-- Everything here runs with tracing on, so that its lines are run too.
modules.LrPrefs = { prefsForPlugin = function() return { traceLogging = true } end }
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
local memberships = {} -- asset identifier -> the album identifiers holding it
local sentIds = {} -- the id of each photo in the last manifest
local commands = {} -- what the helper was asked to do, other than checking the library
local everything = {} -- the same with those checks
local albums = {}
local imported = 0
local restoreFailure = '' -- extra XML on each imported photo's result
local noIdentifier -- the helper calls an import a success and does not say what it made
local crashAfter -- how many photos the helper imports before dying, or 'before the album'
local albumsMade = 0 -- how many albums imports have made
local deleteFailure -- error code deletions fail with
local duringDelete -- what else happens while a deletion waits on Photos and the user
local launchError -- raised by the launcher once the helper has run
local helperFiles = {} -- every file the plugin has handed the helper
local logLines = {}
local traceLines = {}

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
    local album
    for _, block in ipairs(manifest.children) do
        if block:name() == 'album' then
            -- As the helper does: an album that is not recorded, or not there, is made, and it
            -- is in the journal before anything is imported.
            album = childText(block, 'identifier')
            if crashAfter == 'before the album' then
                journal:close()
                return nil
            end
            if not album or albums[album] == false then
                albumsMade = albumsMade + 1
                album = 'batch-made-' .. albumsMade
            end
            journal:write('album ' .. album .. '\n')
        end
    end
    local results = {}
    sentIds = {}
    for _, block in ipairs(manifest.children) do
        for _, photo in ipairs(block:name() == 'photos' and block.children or {}) do
            local reuse = childText(photo, 'reuseIdentifier')
            local path = childText(photo, 'path')
            local body
            table.insert(sentIds, childText(photo, 'id'))
            if crashAfter == 0 then
                crashed = true
                break
            end
            crashAfter = crashAfter and crashAfter - 1
            if reuse and not library[reuse] then
                body = '<status>error</status><errorCode>REUSE_MISSING</errorCode>'
            else
                local identifier = reuse
                local restored = ''
                if not reuse then
                    imported = imported + 1
                    identifier = 'imported-' .. imported
                    library[identifier] = true
                    journal:write(identifier .. '\n')
                    memberships[identifier] = {}
                    -- An import joins the albums of the asset it replaces, and reports them. A
                    -- deleted one is in none.
                    local previous = childText(photo, 'previousIdentifier')
                    for name in pairs(library[previous] and memberships[previous] or {}) do
                        memberships[identifier][name] = true
                        restored = restored .. '<album><identifier>' .. name .. '</identifier></album>'
                    end
                end
                if album then
                    memberships[identifier] = memberships[identifier] or {}
                    memberships[identifier][album] = true
                end
                body = '<status>success</status>'
                    .. (noIdentifier and '' or '<localIdentifier>' .. identifier .. '</localIdentifier>')
                    .. '<url>photos:x</url>'
                    .. (reuse and '<reused>true</reused>' or restoreFailure)
                    .. (restored ~= '' and '<albumsRestored>' .. restored .. '</albumsRestored>' or '')
            end
            table.insert(results, '<result id="' .. childText(photo, 'id') .. '" path="'
                .. (path or '') .. '">' .. body .. '</result>')
        end
    end
    if crashed then journal:write('cut-sho') end
    journal:close()
    if crashed then return nil end
    return '<batchImportResult><status>success</status>'
        .. (album and '<album><identifier>' .. album .. '</identifier></album>' or '')
        .. '<results>' .. table.concat(results)
        .. '</results></batchImportResult>'
end

local modulesByPath = {}
modulesByPath['lib/Logger'] = {
    info = function(_, line) table.insert(logLines, line) end,
    error = function(_, line) table.insert(logLines, line) end,
    trace = function(_, line) table.insert(traceLines, line) end,
    enable = function() end,
}
modulesByPath['lib/Shell'] = {
    executeAppWithOutput = function(_, arguments)
        yields('launching the helper')
        -- Record the listed assets in place of the file that holds them.
        local assets = {}
        local shown = table.concat(arguments, ' ')
        for i = 2, #arguments do
            if arguments[i - 1]:find('^%-%-') and arguments[i]:find('^/tmp/') then
                table.insert(helperFiles, arguments[i])
            end
        end
        if arguments[#arguments - 1] == '--assets-from' then
            assets = {}
            for id in readFile(arguments[#arguments]):gmatch('[^\n]+') do table.insert(assets, id) end
            shown = table.concat(arguments, ' ', 1, #arguments - 2)
            if #assets > 0 then shown = shown .. ' ' .. table.concat(assets, ' ') end
        end
        table.insert(everything, shown)
        if arguments[1] ~= 'recognize' then table.insert(commands, shown) end
        local xml
        if arguments[1] == 'delete' and duringDelete then duringDelete() end
        if arguments[1] == 'import' then
            xml = runImport(arguments[3], arguments[5])
            if not xml then
                return 0, '', '', { state = 'signaled', signal = 6, rawStatus = 6 }
            end
        elseif arguments[1] == 'delete' and deleteFailure then
            xml = '<deleteResult><status>error</status><errorCode>' .. deleteFailure
                .. '</errorCode></deleteResult>'
        elseif arguments[1] == 'delete' then
            -- As the helper does: an asset Photos does not have is not an error, but it is
            -- named, and only the ones it had are counted.
            local found, missing = 0, ''
            for _, id in ipairs(assets) do
                if library[id] then
                    found = found + 1
                else
                    missing = missing .. '<identifier>' .. id .. '</identifier>'
                end
                library[id] = nil
            end
            xml = '<deleteResult><status>success</status><deletedCount>' .. found
                .. '</deletedCount>' .. (missing ~= '' and '<missing>' .. missing .. '</missing>' or '')
                .. '</deleteResult>'
        elseif arguments[1] == 'recognize' then
            -- As the helper does: at least half of the photos named have to be in Photos.
            local found = 0
            for i = 2, #arguments do
                if library[arguments[i]] then found = found + 1 end
            end
            xml = found * 2 >= #arguments - 1
                and '<collectionResult><status>success</status></collectionResult>'
                or '<collectionResult><status>error</status>'
                    .. '<errorCode>LIBRARY_NOT_RECOGNIZED</errorCode></collectionResult>'
        elseif arguments[2] ~= 'ensure' and arguments[2] ~= 'delete'
            and albums[arguments[4]] == false then
            -- Deleting one that is gone already is no failure, and making one is the point.
            xml = '<collectionResult><status>error</status><errorCode>ALBUM_NOT_FOUND</errorCode>'
                .. '</collectionResult>'
        elseif arguments[2] ~= 'ensure' and albums[arguments[4]] == 'broken' then
            xml = '<collectionResult><status>error</status><errorCode>COLLECTION_FAILED</errorCode>'
                .. '</collectionResult>'
        else
            -- As the helper does: a sync sets the album to exactly the assets it is given, and
            -- names the ones Photos does not have.
            local missing = ''
            if arguments[2] == 'sync' then
                for _, held in pairs(memberships) do held[arguments[4]] = nil end
                for _, id in ipairs(assets) do
                    if library[id] then
                        memberships[id] = memberships[id] or {}
                        memberships[id][arguments[4]] = true
                    else
                        missing = missing .. '<identifier>' .. id .. '</identifier>'
                    end
                end
            end
            xml = '<collectionResult><status>success</status><identifier>made-album</identifier>'
                .. (missing ~= '' and '<missing>' .. missing .. '</missing>' or '')
                .. '</collectionResult>'
        end
        if launchError then error(launchError, 0) end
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
    photo.properties.photosAssetOwner = identifier and 'UUID-' .. photo.localIdentifier
    function photo:getRawMetadata(key)
        return ({ uuid = 'UUID-' .. self.localIdentifier, isVirtualCopy = self.master ~= nil,
            countVirtualCopies = self.copies or 0 })[key]
    end
    function photo:getFormattedMetadata() return 'IMG_' .. self.localIdentifier end
    function photo:getPropertyForPlugin(_, key) return self.properties[key] end
    function photo:setPropertyForPlugin(_, key, value) self.properties[key] = value end
    return yielding('photo', photo)
end

--- A photo as it was published before the owner of an identifier was recorded.
local function newOldPhoto(identifier)
    local photo = newPhoto(identifier)
    photo.properties.photosAssetOwner = nil
    return photo
end

--- A virtual copy, which Lightroom hands everything recorded on its master.
local function newVirtualCopy(master)
    local photo = newPhoto()
    for key, value in pairs(master.properties) do photo.properties[key] = value end
    photo.master = master
    master.copies = (master.copies or 0) + 1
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
    return yielding('published photo', published)
end

local function newCollection(name, publishedPhotos, remoteId)
    local collection = { localIdentifier = newId(), remoteId = remoteId }
    function collection:type() return 'LrPublishedCollection' end
    function collection:getName() return name end
    function collection:getPublishedPhotos() return publishedPhotos end
    function collection:getRemoteId() return self.remoteId end
    function collection:setRemoteId(value) self.remoteId = value end
    function collection:getCollectionInfoSummary() return { isDefaultCollection = false } end
    return yielding('collection', collection)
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
    -- As the SDK has it: a busy catalog raises unless the call says how long to wait, and a
    -- wait that runs out returns 'aborted' without running anything.
    function catalog:withWriteAccessDo(_, fn, timeoutParams)
        return self:withPrivateWriteAccessDo(fn, timeoutParams)
    end
    function catalog:withPrivateWriteAccessDo(fn, timeoutParams)
        if self.busy and not (timeoutParams and timeoutParams.timeout) then
            error('blocked by another write access call')
        end
        if self.busy == 'for good' then return 'aborted' end
        if self.busy == 'for one write' then
            self.busy = nil
            return 'aborted'
        end
        fn()
        return 'executed'
    end
    yielding('catalog', catalog)
    for _, collection in ipairs(collections) do collection.catalog = catalog end
    commands, everything = {}, {}
end

--- Publish photos to a collection, every one of them rendering to the same path.
local function publish(collection, photos, onRecorded)
    local renditions = {}
    for _, photo in ipairs(photos) do
        local rendition = { photo = photo, destinationPath = '/tmp/IMG_0001.jpg' }
        function rendition:skipRender() self.skipped = true end
        function rendition:waitForRender()
            assert(not self.skipped)
            return true, self.destinationPath
        end
        function rendition:recordPublishedPhotoId(value)
            self.recorded = value
            if onRecorded then onRecorded(value) end
        end
        function rendition:recordPublishedPhotoUrl() end
        function rendition:uploadFailed(message) self.failure = message end
        table.insert(renditions, rendition)
    end
    local session = {
        countRenditions = function() return #renditions end,
        recordRemoteCollectionId = function(_, id) collection.remoteId = id end,
        recordRemoteCollectionUrl = function(_, url) collection.remoteUrl = url end,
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
-- Each photo goes by Lightroom's own identifier for it, which is what its result is matched on.
assert(sentIds[1] == tostring(a.localIdentifier) and sentIds[2] == tostring(b.localIdentifier))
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
memberships['usual'] = { ['third-album'] = true, ['fourth-album'] = true }
local usualFirst, usualSecond = newPublishedPhoto(usual, 'usual'), newPublishedPhoto(usual, 'usual')
usualFirst.edited, usualSecond.edited = true, true
local third = newCollection('Third', { usualFirst }, 'third-album')
newCatalog({ third, newCollection('Fourth', { usualSecond }, 'fourth-album') })
attempt = publish(third, { usual })[1]
assert(usualSecond.remoteId == attempt.recorded and not usualSecond.edited)
print('PASS: a photo deleted in Photos imports again on the next publish')

-- With two albums left behind, publishing one of them does not answer for the other. The
-- replacement inherits the albums of the copy before it, and that copy was never in the second.
do
    library, memberships = {}, {}
    local lost = newPhoto('deleted')
    local inKept, inOther = newPublishedPhoto(lost, 'deleted'), newPublishedPhoto(lost, 'deleted')
    local inAdded = {}
    local kept = newCollection('Kept', { inKept }, 'kept-album')
    local otherAlbum = newCollection('Other', { inOther }, 'other-album')
    local added = newCollection('Added', inAdded, 'added-album')
    newCatalog({ kept, otherAlbum, added })

    publish(added, { lost })
    local copy = publish(added, { lost })[1]
    assert(inKept.edited and inOther.edited, 'neither album holds the new asset yet')
    -- What Lightroom records for the collection that published.
    table.insert(inAdded, newPublishedPhoto(lost, copy.recorded))

    copy = publish(kept, { lost })[1]
    inKept.remoteId, inKept.edited = copy.recorded, false
    assert(memberships[copy.recorded]['added-album'] and memberships[copy.recorded]['kept-album'])
    assert(not inAdded[1].edited, 'the replacement inherited that album, so it is current')
    assert(not memberships[copy.recorded]['other-album'])
    assert(inOther.edited, 'the other album still has no copy, so it keeps asking to publish')

    copy = publish(otherAlbum, { lost })[1]
    assert(memberships[copy.recorded]['other-album'] and memberships[copy.recorded]['kept-album']
        and memberships[copy.recorded]['added-album'])
    assert(not inKept.edited and not inAdded[1].edited)
end

-- The default collection has no album to be missing from, so it is not left asking for a
-- publish that would only replace the asset again.
do
    library, memberships = {}, {}
    local lost = newPhoto('deleted')
    local inDefault = newPublishedPhoto(lost, 'deleted')
    local default = newCollection('Apple Photos', { inDefault })
    function default:getCollectionInfoSummary() return { isDefaultCollection = true } end
    local added = newCollection('Added', {}, 'added-album')
    newCatalog({ default, added })

    publish(added, { lost })
    assert(inDefault.edited, 'marked so that the next publish stops reusing the dead asset')
    local copy = publish(added, { lost })[1]
    assert(inDefault.remoteId == copy.recorded and not inDefault.edited)
end

-- A reused asset is not replaced, so the helper reports nothing about the albums it is in. A
-- collection that only named an older identifier is re-pointed and otherwise left as it was.
do
    library = { ['kept'] = true }
    memberships = { ['kept'] = { ['one-album'] = true, ['two-album'] = true } }
    local photo = newPhoto('kept')
    local inTwo = newPublishedPhoto(photo, 'older')
    local one = newCollection('One', { newPublishedPhoto(photo, 'kept') }, 'one-album')
    local two = newCollection('Two', { inTwo }, 'two-album')
    local three = newCollection('Three', {}, 'three-album')
    newCatalog({ one, two, three })
    local copy = publish(three, { photo })[1]
    assert(copy.skipped and copy.recorded == 'kept')
    assert(inTwo.remoteId == 'kept' and not inTwo.edited, 'its album already holds the asset')
end
print('PASS: only the albums that got the new asset stop asking to publish')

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

commands, everything = {}, {}
local repaired = modulesByPath['lib/Albums'].reconcile(lost)
assert(repaired.status == 'success' and lost.remoteId == 'made-album')
-- Before making it again, it asks whether Photos still has the catalog's photos.
assert(table.concat(everything, '|') == 'album sync --identifier deleted-album both|recognize both'
    .. '|album ensure --name=Lost|album sync --identifier made-album both', table.concat(everything, '|'))
assert(repaired.recreated, 'the caller is told the album had to be made again')

-- The menu action says so, since an album coming back should not be a surprise.
do
    albums = { ['gone-1'] = false, ['gone-2'] = false }
    local stays = newCollection('Stays', {}, 'here')
    newCatalog({ newCollection('One', {}, 'gone-1'), newCollection('Two', {}, 'gone-2'), stays })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(dialogs[#dialogs] == 'Albums reconciled')
    assert(dialogText:find('Updated 3 albums', 1, true), dialogText)
    assert(dialogText:find('Made 2 albums again that Photos no longer had.', 1, true), dialogText)

    newCatalog({ stays }, { stays })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(not dialogText:find('again', 1, true), dialogText)

    -- Made again and then failing still counts, since the new album is in Photos either way.
    albums = { ['gone-3'] = false, ['made-album'] = 'broken' }
    newCatalog({ newCollection('Three', {}, 'gone-3') })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(dialogs[#dialogs] == 'Some albums could not be reconciled')
    assert(dialogText:find('Made 1 album again that Photos no longer had.', 1, true), dialogText)
end

-- With Photos on a different library every album is missing, and making them again would
-- replace each collection's record of its real one. Too few of the catalog's photos being
-- there is how that shows. It is asked before the first album would be made again, and the
-- run stops there, an empty collection's album included.
do
    albums = { ['real-1'] = false, ['real-2'] = false, ['real-3'] = false }
    library = {}
    local full = newCollection('Full', { newPublishedPhoto(newPhoto('elsewhere-1'), 'elsewhere-1'),
        newPublishedPhoto(newPhoto('elsewhere-2'), 'elsewhere-2') }, 'real-1')
    local empty = newCollection('Empty', {}, 'real-2')
    local wiped = newCollection('Wiped',
        { newPublishedPhoto(newPhoto('elsewhere-3'), 'elsewhere-3') }, 'real-3')
    local function unchanged()
        return empty.remoteId == 'real-2' and full.remoteId == 'real-1' and wiped.remoteId == 'real-3'
    end

    newCatalog({ empty, full, wiped })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(table.concat(everything, '|') == 'album sync --identifier real-2'
        .. '|recognize elsewhere-1 elsewhere-2 elsewhere-3', table.concat(everything, '|'))
    assert(unchanged(), 'every collection keeps the album it has in its own library')
    assert(dialogs[#dialogs] == 'Some albums could not be reconciled')
    assert(dialogText == 'Updated 0 albums in Apple Photos to match Lightroom.\n\n'
        .. 'Empty: LIBRARY_NOT_RECOGNIZED', dialogText)

    -- One photo there is not enough. A single publish made while Photos was on the wrong
    -- library leaves one, along with an album for its collection.
    library = { planted = true }
    local published = newCollection('Published',
        { newPublishedPhoto(newPhoto('planted'), 'planted') }, 'made-there')
    newCatalog({ published, full, empty, wiped })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(unchanged() and dialogs[#dialogs] == 'Some albums could not be reconciled')
    assert(dialogText:find('Updated 1 album ', 1, true)
        and dialogText:find('Full: LIBRARY_NOT_RECOGNIZED', 1, true), dialogText)

    -- On the right library most of the photos are there, so a collection whose album and
    -- photos really were deleted gets its album back like any other.
    library = { ['elsewhere-1'] = true, ['elsewhere-2'] = true }
    newCatalog({ empty, full, wiped }, { wiped })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(wiped.remoteId == 'made-album' and dialogs[#dialogs] == 'Albums reconciled')
    assert(empty.remoteId == 'real-2' and full.remoteId == 'real-1', 'only what was selected')

    -- And where Photos has been emptied of most of the catalog, a collection whose own
    -- photos are still there gets its album back all the same.
    wiped.remoteId = 'real-3'
    library = { ['elsewhere-3'] = true }
    newCatalog({ empty, full, wiped }, { wiped })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(table.concat(everything, '|') == 'album sync --identifier real-3 elsewhere-3'
        .. '|recognize elsewhere-1 elsewhere-2 elsewhere-3|recognize elsewhere-3'
        .. '|album ensure --name=Wiped|album sync --identifier made-album elsewhere-3',
        table.concat(everything, '|'))
end

-- The sample is an even share from every collection, spread through each one. A run with no
-- album to make again never asks, and the default collection alone launches nothing at all.
do
    albums, library = { ['big-album'] = false }, {}
    local rows = {}
    for i = 1, 250 do
        rows[i] = newPublishedPhoto(newPhoto('big-' .. i), 'big-' .. i)
        library['big-' .. i] = true
    end
    library['small-1'] = true
    local big = newCollection('Big', rows, 'big-album')
    local small = newCollection('Small',
        { newPublishedPhoto(newPhoto('small-1'), 'small-1') }, 'small-album')
    newCatalog({ big, small }, { big })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    local sample = everything[2]
    assert(select(2, sample:gsub('%S+', '')) == 52, sample)
    assert(sample:find('^recognize big%-1 big%-6 ') and sample:find(' big%-246 small%-1$'), sample)
    assert(big.remoteId == 'made-album')

    newCatalog({ small }, { small })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(table.concat(everything, '|') == 'album sync --identifier small-album small-1',
        table.concat(everything, '|'))

    local default = newCollection('Apple Photos',
        { newPublishedPhoto(newPhoto('small-1'), 'small-1') })
    function default:getCollectionInfoSummary() return { isDefaultCollection = true } end
    newCatalog({ default }, { default })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(#everything == 0 and dialogs[#dialogs] == 'Nothing to reconcile')
end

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
memberships = { old = { ['plain-album'] = true } }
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

-- The album was made before the first photo, so a batch that dies on a collection's first
-- publish has one too. It is recorded, or the next publish would make another beside it. The
-- same goes for one made in place of an album deleted in Photos.
for _, recorded in ipairs({ false, 'deleted-album' }) do
    library, memberships, albums = {}, {}, { ['deleted-album'] = false }
    local photos = { newPhoto(), newPhoto() }
    local fresh = newCollection('Fresh', {}, recorded or nil)
    newCatalog({ fresh })
    local before = albumsMade
    crashAfter = 1
    local failed = publish(fresh, photos)
    crashAfter = nil
    assert(failed[1].failure and failed[2].failure)
    local made = 'batch-made-' .. (before + 1)
    assert(fresh.remoteId == made and fresh.remoteUrl:find(made, 1, true), tostring(fresh.remoteId))
    assert(commands[#commands] == 'delete imported-' .. imported,
        'only the photo is deleted: ' .. commands[#commands])
    assert(next(library) == nil)

    local again = publish(fresh, photos)
    assert(albumsMade == before + 1 and fresh.remoteId == made, 'one album, used twice')
    for _, rendition in ipairs(again) do
        assert(not rendition.failure and memberships[rendition.recorded][made])
    end
end

-- One that dies before it has an album leaves what the collection had, and so does a later
-- failure on a collection whose album is fine.
for _, when in ipairs({ 'before the album', 0 }) do
    library, albums = {}, {}
    local settled = newCollection('Settled', {}, 'settled-album')
    newCatalog({ settled })
    crashAfter = when
    assert(publish(settled, { newPhoto() })[1].failure)
    crashAfter = nil
    assert(settled.remoteId == 'settled-album')
end
albums = {}
print('PASS: a batch that fails keeps the album it made')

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
assert(not fine and failure:find('The album was deleted, but its photos may still be in Photos', 1, true))
assert(failure:find('delete its photos in Photos yourself', 1, true), failure)
-- Those photos are not written down as old copies. They are still their photos' own assets,
-- and that list would not spare them once Lightroom had put the collection back.
assert(catalog.leftoverCopies == nil, tostring(catalog.leftoverCopies))

-- Put back and reconciled, a photo whose row had drifted keeps the copy it names.
library = { photocopy = true, rowcopy = true }
local returned = newPhoto('photocopy')
local returnedRow = newPublishedPhoto(returned, 'rowcopy')
local back = newCollection('Back', { returnedRow }, 'back-album')
newCatalog({ back }, { back })
deleteFailure = 'USER_CANCELLED'
fine, failure = pcall(provider.deletePublishedCollection, {},
    { publishedCollection = back, remoteId = 'back-album', photoIds = { 'rowcopy' } })
deleteFailure = nil
-- It has to be the photo deletion that was refused, with both copies still there.
assert(not fine and failure:find('may still be in Photos', 1, true), tostring(failure))
assert(library.photocopy and library.rowcopy and catalog.leftoverCopies == nil)
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(library.photocopy and not library.rowcopy, 'only the copy nothing names goes')
assert(Assets.identifier(returned) == 'photocopy' and returnedRow.remoteId == 'photocopy')
print('PASS: deleting a collection handles a missing album and a refused deletion')

-- Photos not having a recorded copy says nothing about where the copy is, so it stays
-- recorded. On another library that is every one of them.
local Leftovers, Albums = modulesByPath['lib/Leftovers'], modulesByPath['lib/Albums']
local here, there = newPhoto('here'), newPhoto('there')
local hereRow = newPublishedPhoto(here, 'here')
local settled = newCollection('Settled', { hereRow, newPublishedPhoto(there, 'there') },
    'settled-album')
newCatalog({ settled })
catalog.leftoverCopies = 'stray'
library = {}
local swept = Leftovers.delete(catalog, Albums.buildIndex(catalog), {})
assert(swept.status == 'success' and swept.deletedCount == 0 and swept.remaining == 0)
assert(table.concat(commands, ' | ') == 'delete stray', 'Photos is asked, with no check first')
assert(catalog.leftoverCopies == 'stray', 'still recorded for when Photos is switched back')
hereRow.edited = true
publish(settled, { here })
assert(catalog.leftoverCopies == 'stray', 'a publish there does not forget it either')

-- Reconcile asks again too, and claims nothing for it.
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(dialogs[#dialogs] == 'Albums reconciled' and catalog.leftoverCopies == 'stray')
assert(not dialogText:find('Deleted', 1, true) and not dialogText:find('still in Photos', 1, true),
    dialogText)

-- Of copies from two libraries, the one Photos had goes and the other stays recorded.
library = { here = true, there = true, near = true }
catalog.leftoverCopies = 'stray near'
swept = Leftovers.delete(catalog, Albums.buildIndex(catalog), {})
assert(swept.deletedCount == 1 and not library.near)
assert(catalog.leftoverCopies == 'stray', tostring(catalog.leftoverCopies))

-- Back on the library it is in, it goes as well.
library.stray = true
Leftovers.delete(catalog, Albums.buildIndex(catalog), {})
assert(not library.stray and catalog.leftoverCopies == nil)
print('PASS: a recorded copy is forgotten only when Photos had it to delete')

-- Deleting waits on Photos and on the user, and another publish can record a copy of its own
-- in that time. Neither may write over the other.
local index = Albums.buildIndex(catalog)
library.a1, library.b1 = true, true
deleteFailure = 'USER_CANCELLED'
duringDelete = function() catalog.leftoverCopies = 'b1' end
Leftovers.delete(catalog, index, { 'a1' })
assert(catalog.leftoverCopies == 'a1 b1', tostring(catalog.leftoverCopies))
deleteFailure = nil
duringDelete = function() catalog.leftoverCopies = catalog.leftoverCopies .. ' c1' end
Leftovers.delete(catalog, index, {})
assert(not library.a1 and not library.b1)
assert(catalog.leftoverCopies == 'c1', tostring(catalog.leftoverCopies))
duringDelete = nil

-- A list that could not be read is not an empty one to write over.
local read, failures = catalog.getPropertyForPlugin, 1
function catalog:getPropertyForPlugin(...)
    failures = failures - 1
    if failures >= 0 then error('the catalog is busy') end
    return read(self, ...)
end
deleteFailure = 'DELETE_FAILED'
Leftovers.delete(catalog, index, { 'd1' })
assert(catalog.leftoverCopies == 'd1 c1', tostring(catalog.leftoverCopies))
catalog.getPropertyForPlugin = read

-- The catalog is often busy as a publish ends, so the record waits for it, and the log names
-- the copies when the wait runs out.
catalog.leftoverCopies, catalog.busy = nil, true
Leftovers.delete(catalog, index, { 'e1' })
assert(catalog.leftoverCopies == 'e1', 'recorded once the catalog was free')
catalog.busy, logLines = 'for good', {}
Leftovers.delete(catalog, index, { 'f1' })
assert(table.concat(logLines, '\n'):find('(f1 e1 were not deleted): Lightroom was busy', 1, true),
    table.concat(logLines, '\n'))
catalog.busy, deleteFailure = nil, nil
print('PASS: the record of old copies survives overlapping, failed and delayed writes')

-- The album being published to refusing a photo loses nothing its old copy records, so the
-- old copy goes as usual. The user still hears about the album.
library = { early = true }
memberships = { early = { ['held-album'] = true } }
local moved = newPhoto('early')
local movedRow = newPublishedPhoto(moved, 'early')
movedRow.edited = true
local fresh = newCollection('Fresh', {}, 'fresh-album/L0/040')
newCatalog({ newCollection('Held', { movedRow }, 'held-album'), fresh })
restoreFailure = '<albumsFailed><album><identifier>fresh-album/L0/040</identifier>'
    .. '<title>Fresh</title></album></albumsFailed>'
dialogs = {}
attempt = publish(fresh, { moved })[1]
assert(not attempt.failure and not library.early, 'the old copy held nothing the new one lacks')
assert(#dialogs == 1 and dialogText:find('album "Fresh"', 1, true), dialogText)
assert(not dialogText:find('kept', 1, true), 'nothing says a copy was kept: ' .. dialogText)

-- A lost favorite does keep the old copy. The log names the photo as the dialog does, and
-- does not say the kept copy was replaced. An album without a title still gets a name.
library = { was = true }
local starred = newPhoto('was')
local starredRow = newPublishedPhoto(starred, 'was')
starredRow.edited = true
local stars = newCollection('Stars', { starredRow }, 'stars-album')
newCatalog({ stars })
restoreFailure = '<favoriteFailed>true</favoriteFailed><albumsFailed><album>'
    .. '<identifier>nameless</identifier><title></title></album></albumsFailed>'
logLines = {}
attempt = publish(stars, { starred })[1]
restoreFailure = ''
local log = table.concat(logLines, '\n')
assert(library.was and dialogText:find('it is still in Photos', 1, true), dialogText)
assert(dialogText:find('album "Untitled", favorite (old copy kept)', 1, true), dialogText)
assert(log:find('on IMG_' .. starred.localIdentifier .. ' (' .. attempt.recorded
    .. '), old copy kept: was', 1, true), log)
assert(not log:find('replacing was', 1, true), 'a kept copy was not replaced')
print('PASS: an old copy is kept only for what it alone records')

-- A collection that cannot be reconciled is no reason to leave old copies behind. A deletion
-- in the same run that did not go through is, since it is the same question again.
library = { solid = true, drifted = true, spare = true }
albums = { ['stuck-album'] = 'broken' }
local solid = newPhoto('solid')
local solidRow = newPublishedPhoto(solid, 'drifted')
newCatalog({ newCollection('Stuck', {}, 'stuck-album'),
    newCollection('Fine', { solidRow }, 'fine-album') })
-- Whether the user refused or Photos failed, the copies were asked about a moment ago.
for _, failure in ipairs({ 'USER_CANCELLED', 'DELETE_FAILED' }) do
    solidRow.remoteId, catalog.leftoverCopies = 'drifted', 'spare'
    deleteFailure, commands = failure, {}
    dofile(ROOT .. 'ReconcileAlbums.lua')
    local deletions = 0
    for _, command in ipairs(commands) do
        if command:find('^delete ') then deletions = deletions + 1 end
    end
    assert(deletions == 1 and library.spare, 'asked once, not again for the copies left over')
    assert(not dialogText:find('Old copies:', 1, true), 'and its failure is reported once')
end
deleteFailure = nil
dofile(ROOT .. 'ReconcileAlbums.lua')
assert(dialogs[#dialogs] == 'Some albums could not be reconciled')
assert(not library.spare and not library.drifted and catalog.leftoverCopies == nil)
albums = {}
print('PASS: reconcile clears old copies unless a deletion has just been refused or failed')

-- Two tasks handing the helper a list at the same moment must not share a file. The clock
-- here never moves, which is the worst case. A launch that raises leaves no file behind.
do
    local Importer = modulesByPath['lib/Importer']
    library = { mine = true, theirs = true }
    helperFiles = {}
    local nested
    duringDelete = function()
        duringDelete = nil
        nested = Importer.syncAlbum('other-album', { 'theirs' })
    end
    local outer = Importer.deletePhotos({ 'mine' })
    assert(outer.status == 'success' and nested.status == 'success')
    assert(#helperFiles == 2 and helperFiles[1] ~= helperFiles[2], table.concat(helperFiles, ' '))
    assert(not library.mine and library.theirs, 'each helper worked on its own list')

    helperFiles = {}
    launchError = 'the task was cancelled'
    local ok, raised = pcall(Importer.syncAlbum, 'other-album', { 'theirs' })
    assert(not ok and raised == 'the task was cancelled', tostring(raised))
    ok = pcall(Importer.importPhotos, { { id = '1', path = '/tmp/IMG_0001.jpg' } }, nil)
    launchError = nil
    assert(not ok and #helperFiles == 3, 'a list, a manifest and a journal: ' .. #helperFiles)
    for _, path in ipairs(helperFiles) do
        local file = io.open(path, 'r')
        if file then file:close() end
        assert(not file, path .. ' was left behind')
    end
end
print('PASS: helper files are not shared between tasks or left behind')

-- A launch that raises hands nothing back, so what is known has to be kept another way: the
-- photos a batch had imported go in the log, and copies being deleted are written down.
do
    local Importer, Leftovers = modulesByPath['lib/Importer'], modulesByPath['lib/Leftovers']
    library = {}
    newCatalog({})
    launchError, logLines = 'the task was cancelled', {}
    local ok = pcall(Importer.importPhotos, { { id = '1', path = '/tmp/IMG_0001.jpg' } }, nil)
    assert(not ok and library['imported-' .. imported])
    assert(table.concat(logLines, '\n'):find('had imported imported-' .. imported .. ', which are left in Photos',
        1, true), table.concat(logLines, '\n'))

    library.old1 = true
    local raised
    ok, raised = pcall(Leftovers.delete, catalog, modulesByPath['lib/Albums'].buildIndex(catalog),
        { 'old1' })
    launchError = nil
    assert(not ok and raised == 'the task was cancelled', tostring(raised))
    assert(catalog.leftoverCopies == 'old1', tostring(catalog.leftoverCopies))
end
print('PASS: a launch that raises still leaves a record')

-- The question before reconciling everything is about the collections that have an album.
-- The built-in one has none, so it is not counted, and alone it is nothing to ask about.
do
    local builtIn = newCollection('Apple Photos', {})
    function builtIn:getCollectionInfoSummary() return { isDefaultCollection = true } end
    library = { own = true }
    newCatalog({ builtIn, newCollection('Own', { newPublishedPhoto(newPhoto('own'), 'own') }, 'own-album') })
    dialogs = {}
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(dialogs[1] == 'Reconcile 1 collection?' and dialogs[2] == 'Albums reconciled',
        table.concat(dialogs, ' | '))

    newCatalog({ builtIn })
    dialogs = {}
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(#dialogs == 1 and dialogs[1] == 'Nothing to reconcile', table.concat(dialogs, ' | '))
end
print('PASS: reconciling everything asks only about collections with an album')

-- A write to the catalog waits its turn, and the photo and the collection always end up
-- naming the same asset, whether or not the turn comes.
do
    local photo = newPhoto('v1')
    local row, other = newPublishedPhoto(photo, 'v1'), newPublishedPhoto(photo, 'v1')
    local shared = newPhoto('shared')
    local target = newCollection('Busy', { row }, 'busy-album')
    row.edited, other.edited = true, true
    library = { v1 = true, shared = true }
    memberships = { v1 = { ['busy-album'] = true, ['other-album'] = true } }
    newCatalog({ target, newCollection('Other', { other, newPublishedPhoto(shared, 'shared') },
        'other-album') })

    -- For good: nothing counts as published, the reused photo included. The new copy is the
    -- one that goes, and the reused asset, which is still its photo's own, does not.
    catalog.busy, logLines, dialogs = 'for good', {}, {}
    local before = imported
    local failed, reused = (table.unpack or unpack)(publish(target, { photo, shared }))
    assert(imported == before + 1 and reused.skipped)
    assert(not failed.recorded and failed.failure:find('Lightroom was busy', 1, true), failed.failure)
    assert(library.v1 and not library['imported-' .. imported], 'the old copy stays and the new one goes')
    assert(library.shared and Assets.identifier(shared) == 'shared')
    assert(Assets.identifier(photo) == 'v1' and row.remoteId == 'v1' and other.remoteId == 'v1')
    assert(row.edited and other.edited and #dialogs == 0)

    -- Refusing to delete the new copy while the catalog is busy leaves the log to name it.
    deleteFailure, logLines = 'USER_CANCELLED', {}
    failed = publish(target, { photo })[1]
    assert(failed.failure and library['imported-' .. imported])
    assert(table.concat(logLines, '\n'):find('(imported-' .. imported .. ' were not deleted)', 1, true))
    deleteFailure = nil

    -- Free again straight after, no other collection is sent to the copy being deleted.
    catalog.busy, dialogs = 'for one write', {}
    failed = publish(target, { photo })[1]
    assert(failed.failure and not catalog.busy and not library['imported-' .. imported])
    assert(other.remoteId == 'v1' and other.edited and library.v1 and #dialogs == 0)

    -- Free again within the wait, the same publish goes through and starts from a clean slate.
    catalog.busy = true
    local done = publish(target, { photo, shared })
    assert(not done[1].failure and done[1].recorded == 'imported-' .. imported)
    assert(Assets.identifier(photo) == done[1].recorded and other.remoteId == done[1].recorded)
    assert(done[2].recorded == 'shared')
    assert(not library.v1 and library[done[1].recorded] and not other.edited)
end
print('PASS: a publish that cannot be recorded fails whole, and the next one starts clean')

-- The photo is written before Lightroom is told it is published, so being stopped between the
-- two leaves the photo ahead of the collection. The next publish repairs that.
do
    local photo = newPhoto('v1')
    local row, other = newPublishedPhoto(photo, 'v1'), newPublishedPhoto(photo, 'v1')
    row.edited = true
    library, memberships = { v1 = true }, {}
    local target = newCollection('Stopped', { row }, 'stopped-album')
    newCatalog({ target, newCollection('Other', { other }, 'other-album') })
    local wrote
    local set = photo.setPropertyForPlugin
    function photo:setPropertyForPlugin(...)
        wrote = true
        return set(self, ...)
    end
    local seen = {}
    local result = publish(target, { photo }, function(value)
        table.insert(seen, wrote and Assets.identifier(photo) == value)
    end)[1]
    assert(#seen == 1 and seen[1], 'the photo has the asset by the time the collection is told')
    -- Lightroom puts what was recorded on the collection; here it never got to.
    assert(row.remoteId == 'v1' and result.recorded == Assets.identifier(photo))
    local again = publish(target, { photo })[1]
    assert(not again.failure and library[again.recorded] and other.remoteId == again.recorded)
    assert(Assets.identifier(photo) == again.recorded and not library[result.recorded])
end
print('PASS: a photo is written before the collection is told')

-- A virtual copy starts with what is recorded on its master, and is a photo of its own all the
-- same. Publishing it takes nothing from the master's asset: not its albums, and not the asset,
-- which goes for a master that was only exported too, with no collection to speak for it.
for _, exported in ipairs({ false, true }) do
    library = { original = true }
    memberships = { original = { ['by-hand'] = true, ['a-album'] = not exported or nil } }
    local master = newPhoto('original')
    local row = newPublishedPhoto(master, 'original')
    local a = newCollection('A', exported and {} or { row }, 'a-album')
    local inB = {}
    local b = newCollection('B', inB, 'b-album')
    newCatalog({ a, b })
    local copy = newVirtualCopy(master)
    local first = publish(b, { copy })[1]
    assert(not first.failure and not first.skipped and first.recorded ~= 'original')
    assert(memberships[first.recorded]['b-album'] and not memberships[first.recorded]['by-hand']
        and not memberships[first.recorded]['a-album'], 'it joins its own album and no other')
    assert(library.original and memberships.original['by-hand'])
    assert(#commands == 1 and commands[1]:find('^import'), table.concat(commands, '|'))
    assert(Assets.identifier(master) == 'original' and row.remoteId == 'original' and not row.edited)
    assert(Assets.identifier(copy) == first.recorded, 'and from here on it has one of its own')

    -- Editing the copy replaces the copy's.
    inB[1] = newPublishedPhoto(copy, first.recorded)
    inB[1].edited = true
    local second = publish(b, { copy })[1]
    assert(not library[first.recorded] and library[second.recorded] and library.original)
    inB[1].remoteId, inB[1].edited = second.recorded, false

    -- Taking it out again deletes the copy's.
    local done = {}
    provider.deletePhotosFromPublishedCollection({}, { second.recorded },
        function(id) table.insert(done, id) end, b.localIdentifier)
    assert(#done == 1 and not library[second.recorded] and library.original)
    assert(Assets.recorded(copy) == nil and copy.properties.photosAssetOwner == nil)
end

-- A master published again after it was copied has moved on, and the copy still holds what it
-- was handed. That is no more the copy's than it was.
do
    library, memberships = { original = true }, { original = { ['by-hand'] = true } }
    local master = newPhoto('original')
    local row = newPublishedPhoto(master, 'original')
    local a, b = newCollection('A', { row }, 'a-album'), newCollection('B', {}, 'b-album')
    newCatalog({ a, b })
    local copy = newVirtualCopy(master)
    row.edited = true
    deleteFailure = 'USER_CANCELLED'
    row.remoteId = publish(a, { master })[1].recorded
    deleteFailure = nil
    assert(library.original and catalog.leftoverCopies == 'original')
    local first = publish(b, { copy })[1]
    assert(library[first.recorded] and not memberships[first.recorded]['by-hand'])
    assert(Assets.identifier(copy) == first.recorded and Assets.identifier(master) == row.remoteId)
end
print('PASS: a virtual copy is published as a photo of its own')

-- A catalog from before owners were recorded. A photo its collection vouches for, and one that
-- was never copied, are replaced as they always were, and get an owner as they are.
do
    library = { vouched = true, plain = true, unsure = true }
    memberships = { vouched = { ['by-hand'] = true }, plain = {}, unsure = {} }
    local vouched, plain, unsure = newOldPhoto('vouched'), newOldPhoto('plain'), newOldPhoto('unsure')
    vouched.copies, unsure.copies = 1, 1
    local vouchedRow = newPublishedPhoto(vouched, 'vouched')
    vouchedRow.edited = true
    local old = newCollection('Old', { vouchedRow }, 'old-album')
    newCatalog({ old })
    local done = publish(old, { vouched, plain, unsure })
    for i, photo in ipairs({ vouched, plain, unsure }) do
        assert(not done[i].failure and Assets.identifier(photo) == done[i].recorded)
        assert(select(2, Assets.identifier(photo)), 'its owner is recorded with it')
    end
    assert(memberships[done[1].recorded]['by-hand'] and not library.vouched and not library.plain)
    assert(library.unsure, 'one that may be a virtual copy\'s is left in Photos')

    -- Reconciling has no asset to change, so it writes nothing to the photos. A write to each
    -- of them could have Lightroom ask for the whole catalog to be published again.
    library = { still = true }
    local still = newOldPhoto('still')
    newCatalog({ newCollection('Still', { newPublishedPhoto(still, 'still') }, 'still-album') })
    catalog.busy = 'for good'
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(dialogs[#dialogs] == 'Albums reconciled', dialogText)
    assert(still.properties.photosAssetOwner == nil and Assets.identifier(still) == 'still')
end
print('PASS: identifiers from before owners were recorded are kept where they are certain')

-- Reconciling with the catalog busy is a failure for each collection that needed a write, in
-- the summary with the rest, and no more than one album is made for each.
do
    local drifted = newPhoto('new')
    library = { new = true, old = true, fine = true }
    local stale = newPublishedPhoto(drifted, 'old')
    local unmade = newCollection('Unmade', { newPublishedPhoto(newPhoto('fine'), 'fine') })
    newCatalog({ unmade, newCollection('Drifted', { stale }, 'drifted-album'),
        newCollection('Fine', { newPublishedPhoto(newPhoto('fine'), 'fine') }, 'fine-album') })
    catalog.busy, dialogs = 'for good', {}
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(dialogs[#dialogs] == 'Some albums could not be reconciled', table.concat(dialogs, ' | '))
    assert(dialogText:find('Updated 1 album ', 1, true), dialogText)
    assert(dialogText:find('Unmade: Lightroom was busy', 1, true), dialogText)
    assert(dialogText:find('a new, empty album called "Unmade"', 1, true), dialogText)
    assert(dialogText:find('Drifted: Lightroom was busy', 1, true), dialogText)
    local ensured = 0
    for _, command in ipairs(commands) do
        ensured = ensured + (command:find('^album ensure') and 1 or 0)
    end
    assert(ensured == 1 and not unmade.remoteId)
    assert(library.old and stale.remoteId == 'old', 'a copy something still names is not deleted')

    catalog.busy = nil
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(dialogs[#dialogs] == 'Albums reconciled', dialogText)
    assert(unmade.remoteId and stale.remoteId == 'new' and not library.old)
end
print('PASS: a catalog too busy to write to is one failure for each album it touches')

-- A photo whose own asset was deleted in Photos, while another collection still names an older
-- copy that is there. That copy is the only one, and the only record of its favorite status and
-- albums, so reconcile keeps it, files it where the photo belongs and asks for a publish.
-- Whichever collection comes first, and with an unrelated photo there to be left alone.
for _, order in ipairs({ { 1, 2 }, { 2, 1 } }) do
    library = { live = true, well = true }
    memberships = { live = { ['their-album'] = true, ['by-hand'] = true } }
    local photo, well = newPhoto('gone'), newPhoto('well')
    local mineRow, theirRow = newPublishedPhoto(photo, 'gone'), newPublishedPhoto(photo, 'live')
    local wellRow = newPublishedPhoto(well, 'well')
    local both = { newCollection('Mine', { mineRow, wellRow }, 'mine-album'),
        newCollection('Theirs', { theirRow }, 'their-album') }
    newCatalog({ both[order[1]], both[order[2]] })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(library.live, 'the only copy Photos has must stay')
    assert(not table.concat(commands, '|'):find('delete', 1, true), table.concat(commands, '|'))
    assert(dialogs[#dialogs] == 'Albums reconciled', dialogText)
    assert(dialogText:find('no longer had the current copy of 1 photo. Publish to put it back.',
        1, true), dialogText)
    assert(mineRow.edited and theirRow.edited, 'every collection asks to publish it')
    assert(not wellRow.edited and wellRow.remoteId == 'well', 'the photo beside it is left alone')
    assert(Assets.identifier(photo) == 'live' and mineRow.remoteId == 'live')
    assert(memberships.live['mine-album'] and memberships.live['their-album'])

    -- Either collection can be published first. The new copy takes over everything the older
    -- one had, and only then does that one go.
    local copy = publish(both[order[1]], { photo })[1]
    assert(not copy.failure and not library.live and library[copy.recorded])
    assert(memberships[copy.recorded]['by-hand'] and memberships[copy.recorded]['mine-album']
        and memberships[copy.recorded]['their-album'])
end

-- With no copy left there is nothing to keep, so it is marked and the next publish imports it.
-- Counted once, though two of the collections publish it, and again on a run before that publish.
do
    library, memberships = { stays = true, also = true }, {}
    local photo = newPhoto('gone')
    local rowA, rowB = newPublishedPhoto(photo, 'gone'), newPublishedPhoto(photo, 'gone')
    local a = newCollection('A', { rowA, newPublishedPhoto(newPhoto('stays'), 'stays') }, 'a-album')
    local b = newCollection('B', { rowB, newPublishedPhoto(newPhoto('also'), 'also') }, 'b-album')
    newCatalog({ a, b })
    for _ = 1, 2 do
        commands = {}
        dofile(ROOT .. 'ReconcileAlbums.lua')
        assert(dialogText:find('Updated 2 albums', 1, true)
            and dialogText:find('current copy of 1 photo.', 1, true), dialogText)
        assert(table.concat(commands, '|') == 'album sync --identifier a-album gone stays'
            .. '|album sync --identifier b-album gone also', table.concat(commands, '|'))
        assert(rowA.edited and rowB.edited)
    end
    local copy = publish(a, { photo })[1]
    assert(not copy.skipped and library[copy.recorded] and Assets.identifier(photo) == copy.recorded)
    assert(rowB.remoteId == copy.recorded and rowB.edited, 'B publishes it to get it into its album')
end

-- The same for a photo only its collection has an identifier for. A missing one is not taken.
do
    library, memberships = { stays = true }, {}
    local photo = newPhoto()
    local row = newPublishedPhoto(photo, 'gone')
    newCatalog({ newCollection('Early', { row, newPublishedPhoto(newPhoto('stays'), 'stays') }, 'early') })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(Assets.identifier(photo) == nil and row.remoteId == 'gone' and row.edited)
end

-- Two older copies, the first of them gone too. The one that is there is found, and a copy that
-- was not looked for keeps its collection to name it.
for _, there in ipairs({ { 'second' }, { 'first', 'second' } }) do
    library, memberships = {}, {}
    for _, id in ipairs(there) do library[id] = true end
    local photo = newPhoto('gone')
    local row, first, second = newPublishedPhoto(photo, 'gone'), newPublishedPhoto(photo, 'first'),
        newPublishedPhoto(photo, 'second')
    local target = newCollection('Target', { row }, 'target')
    newCatalog({ target, newCollection('F', { first }, 'f'), newCollection('S', { second }, 's') })
    local run = {}
    local result = modulesByPath['lib/Albums'].reconcile(target, run)
    assert(result.status == 'success' and run.missing[photo.localIdentifier] and not result.deleted)
    assert(Assets.identifier(photo) == there[1] and row.remoteId == there[1])
    assert(first.remoteId == there[1] and second.remoteId == 'second' and library.second)
    assert(row.edited and first.edited and second.edited)
end

-- An album can be there on the wrong library, left by one publish made while Photos was on it.
-- Nearly all of its photos are missing then, and none of them are marked.
do
    library, memberships = { planted = true }, {}
    local rows = { newPublishedPhoto(newPhoto('planted'), 'planted') }
    for i = 1, 5 do rows[i + 1] = newPublishedPhoto(newPhoto('home-' .. i), 'home-' .. i) end
    newCatalog({ newCollection('Visited', rows, 'visited-album') })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(dialogs[#dialogs] == 'Some albums could not be reconciled')
    assert(dialogText:find('Visited: LIBRARY_NOT_RECOGNIZED', 1, true), dialogText)
    for _, row in ipairs(rows) do assert(not row.edited) end

    -- On the right one, a collection emptied in Photos is marked, since the rest are there.
    local others = {}
    for i = 1, 10 do
        library['other-' .. i] = true
        others[i] = newPublishedPhoto(newPhoto('other-' .. i), 'other-' .. i)
    end
    local emptied = newCollection('Emptied', rows, 'visited-album')
    newCatalog({ emptied, newCollection('Others', others, 'others-album') }, { emptied })
    dofile(ROOT .. 'ReconcileAlbums.lua')
    assert(dialogText:find('current copy of 5 photos. Publish to put them back.', 1, true), dialogText)
    assert(not rows[1].edited and rows[2].edited and rows[6].edited)
end

-- It is mentioned even when the run goes on to fail, as when the user declines to delete
-- another photo's old copy.
do
    library, memberships = { now = true, before = true }, {}
    local rows = { newPublishedPhoto(newPhoto('gone'), 'gone'), newPublishedPhoto(newPhoto('now'), 'before') }
    newCatalog({ newCollection('Declined', rows, 'declined-album') })
    deleteFailure = 'USER_CANCELLED'
    dofile(ROOT .. 'ReconcileAlbums.lua')
    deleteFailure = nil
    assert(rows[1].edited and library.before)
    assert(dialogs[#dialogs] == 'Some albums could not be reconciled')
    assert(dialogText:find('current copy of 1 photo. Publish to put it back.', 1, true), dialogText)
end

-- When it cannot be marked, nothing else about it is written either, so the next run sees the
-- same thing and finishes the job.
do
    library, memberships = { live = true }, {}
    local photo = newPhoto('gone')
    local row, other = newPublishedPhoto(photo, 'gone'), newPublishedPhoto(photo, 'live')
    local target = newCollection('Target', { row }, 'target')
    newCatalog({ target, newCollection('Other', { other }, 'other') })
    catalog.busy = 'for one write'
    local result = modulesByPath['lib/Albums'].reconcile(target)
    assert(result.errorCode == 'CATALOG_WRITE_FAILED'
        and result.errorMessage:find('no longer in Photos', 1, true), result.errorMessage)
    assert(Assets.identifier(photo) == 'gone' and row.remoteId == 'gone' and not row.edited)
    assert(modulesByPath['lib/Albums'].reconcile(target).status == 'success')
    assert(Assets.identifier(photo) == 'live' and row.edited and other.edited and library.live)
end
print('PASS: reconcile keeps the last copy of a photo and asks for it to be published again')

-- On another library everything published is missing, which is not the same as deleted. Publishing,
-- removing and deleting a collection each ask first, and stopping there changes nothing.
do
    local QUESTION = 'Is Photos using the right library?'
    local photo, beside, collection, rows
    local function elsewhere(answer)
        library, memberships, albums = {}, {}, { ['real-album'] = false }
        photo, beside = newPhoto('real-1'), newPhoto('real-2')
        rows = { newPublishedPhoto(photo, 'real-1'), newPublishedPhoto(beside, 'real-2') }
        rows[1].edited = true
        collection = newCollection('Real', rows, 'real-album')
        newCatalog({ collection })
        confirmAnswer, dialogs = answer, {}
    end
    local function untouched()
        assert(#dialogs == 1 and dialogs[1] == QUESTION, table.concat(dialogs, ' | '))
        assert(table.concat(everything, '|') == 'recognize real-1 real-2', table.concat(everything, '|'))
        assert(Assets.identifier(photo) == 'real-1' and Assets.identifier(beside) == 'real-2')
        assert(rows[1].remoteId == 'real-1' and rows[1].edited and collection.remoteId == 'real-album')
        assert(next(library) == nil and catalog.leftoverCopies == nil)
    end
    local acknowledged
    local function remove()
        acknowledged = 0
        provider.deletePhotosFromPublishedCollection({}, { 'real-1' },
            function() acknowledged = acknowledged + 1 end, collection.localIdentifier)
    end
    local function deleteCollection()
        provider.deletePublishedCollection({}, { remoteId = 'real-album',
            publishedCollection = collection, photoIds = { 'real-1', 'real-2' } })
    end

    elsewhere('cancel')
    local ok, raised = pcall(publish, collection, { photo })
    assert(not ok and raised == 'canceled', tostring(raised))
    untouched()
    elsewhere('cancel')
    remove()
    assert(acknowledged == 0, 'Lightroom keeps it in the collection')
    untouched()
    elsewhere('cancel')
    ok, raised = pcall(deleteCollection)
    assert(not ok and raised == 'Nothing was deleted from Apple Photos.', tostring(raised))
    untouched()

    -- A library the user has emptied looks the same, so going ahead has to work.
    elsewhere('ok')
    local copy = publish(collection, { photo })[1]
    assert(not copy.failure and library[copy.recorded] and Assets.identifier(photo) == copy.recorded)
    elsewhere('ok')
    remove()
    assert(acknowledged == 1 and Assets.identifier(photo) == nil)
    elsewhere('ok')
    deleteCollection()
    assert(Assets.identifier(photo) == nil and Assets.identifier(beside) == nil)

    -- Half of the photos being there is the right library, and nobody is asked anything.
    elsewhere('cancel')
    library['real-2'] = true
    assert(not publish(collection, { photo })[1].failure and #dialogs == 0)
    elsewhere('cancel')
    library['real-2'] = true
    remove()
    assert(acknowledged == 1 and #dialogs == 0)

    -- With nothing published there is nothing to tell a library by, and nothing to launch.
    local fresh = newCollection('Fresh', {})
    newCatalog({ fresh })
    assert(not publish(fresh, { newPhoto() })[1].failure and #dialogs == 0)
    assert(#everything == 1 and everything[1]:find('^import'), table.concat(everything, '|'))
    newCatalog({ newCollection('Gone', { newPublishedPhoto(newPhoto('x'), 'x') }), fresh })
    provider.deletePublishedCollection({}, { publishedCollection = fresh, photoIds = {} })
    assert(#everything == 0 and #dialogs == 0, 'nor for a collection with nothing in Photos')

    -- A check that fails some other way says nothing about the library.
    elsewhere('cancel')
    local Importer = modulesByPath['lib/Importer']
    local recognize = Importer.recognizeLibrary
    Importer.recognizeLibrary = function() return { status = 'error', errorCode = 'HELPER_CRASHED' } end
    assert(not publish(collection, { photo })[1].failure and #dialogs == 0)
    Importer.recognizeLibrary = recognize
    confirmAnswer, albums = 'ok', {}
end
print('PASS: nothing is published, removed or deleted on a library that looks wrong without asking')

-- A success that does not name the new copy cannot say which of the others it replaces. It is a
-- failure, and every copy there was stays.
do
    library, memberships = { v1 = true, drifted = true }, { v1 = {}, drifted = {} }
    local photo = newPhoto('v1')
    local row, other = newPublishedPhoto(photo, 'v1'), newPublishedPhoto(photo, 'drifted')
    row.edited, other.edited = true, true
    local target = newCollection('Target', { row }, 'target-album')
    newCatalog({ target, newCollection('Other', { other }, 'other-album') })
    noIdentifier = true
    local result = publish(target, { photo })[1]
    noIdentifier = nil
    assert(result.failure:find('without saying which copy', 1, true) and not result.recorded)
    assert(library.v1 and library.drifted and Assets.identifier(photo) == 'v1')
    assert(row.remoteId == 'v1' and other.remoteId == 'drifted')
end
print('PASS: a success that names no copy deletes none')

-- The default collection can still carry the identifier of an album from before it stopped having
-- one. That album is nobody's to rename or delete.
do
    library, albums = { kept = true }, {}
    local photo = newPhoto('kept')
    local default = newCollection('Apple Photos', { newPublishedPhoto(photo, 'kept') }, 'stale-album')
    function default:getCollectionInfoSummary() return { isDefaultCollection = true } end
    newCatalog({ default })
    provider.renamePublishedCollection({},
        { isDefaultCollection = true, remoteId = 'stale-album', name = 'Renamed' })
    assert(#everything == 0, table.concat(everything, '|'))
    provider.deletePublishedCollection({}, { isDefaultCollection = true, remoteId = 'stale-album',
        publishedCollection = default, photoIds = { 'kept' } })
    assert(table.concat(commands, '|') == 'delete kept', table.concat(commands, '|'))
    assert(not library.kept and Assets.identifier(photo) == nil, 'its photos are still its own')
end
print('PASS: an identifier left on the default collection leads to no album')

-- A collection that drifted onto a copy of its own is all that names it. When the photo leaves that
-- collection and stays in others, the copy is written down for the next time copies are deleted.
do
    local photo, here, there
    local function drift(named, elsewhere, beside)
        library, albums = { current = true, drifted = true }, {}
        photo = newPhoto('current')
        here = newCollection('Here', { newPublishedPhoto(photo, named) }, 'here-album')
        there = newCollection('There', { newPublishedPhoto(photo, elsewhere) }, 'there-album')
        newCatalog({ here, there, beside })
    end
    local function remove(photoID)
        local acknowledged = 0
        provider.deletePhotosFromPublishedCollection({}, { photoID },
            function() acknowledged = acknowledged + 1 end, here.localIdentifier)
        assert(acknowledged == 1 and Assets.identifier(photo) == 'current')
        assert(library.current and library.drifted, 'nothing is deleted without asking')
    end
    local function deleteHere(photoID)
        provider.deletePublishedCollection({}, { remoteId = 'here-album',
            publishedCollection = here, photoIds = { photoID } })
        assert(library.current and library.drifted and Assets.identifier(photo) == 'current')
    end

    drift('drifted', 'current')
    remove('drifted')
    assert(catalog.leftoverCopies == 'drifted', tostring(catalog.leftoverCopies))
    drift('drifted', 'current')
    deleteHere('drifted')
    assert(catalog.leftoverCopies == 'drifted', tostring(catalog.leftoverCopies))

    -- Not when it is the photo's own copy, or when another collection or photo names it too.
    drift('current', 'drifted')
    remove('current')
    assert(catalog.leftoverCopies == nil, tostring(catalog.leftoverCopies))
    drift('drifted', 'drifted')
    remove('drifted')
    assert(catalog.leftoverCopies == nil, tostring(catalog.leftoverCopies))
    drift('drifted', 'current',
        newCollection('Beside', { newPublishedPhoto(newPhoto('drifted'), 'drifted') }, 'beside-album'))
    deleteHere('drifted')
    assert(catalog.leftoverCopies == nil, tostring(catalog.leftoverCopies))

    -- And it goes with the next copy a publish replaces, once the collection no longer names it.
    drift('drifted', 'current')
    remove('drifted')
    local left = catalog.leftoverCopies
    newCatalog({ there })
    catalog.leftoverCopies = left
    there:getPublishedPhotos()[1].edited = true
    assert(not publish(there, { photo })[1].failure and not library.current)
    assert(not library.drifted and catalog.leftoverCopies == nil, tostring(catalog.leftoverCopies))
end
print('PASS: a copy only the collection named is written down when a photo leaves it')

-- Everything above ran with this being watched for.
assert(#badYields == 0, 'inside a plain pcall: ' .. table.concat(badYields, ', '))
print('PASS: nothing that can yield is called inside a plain pcall')
