--[[
    Diagnostics

    What is worth writing down about the catalog when looking into a problem: the asset each
    photo and each collection names, whether a photo is a virtual copy and of what, what
    Lightroom handed a callback, and everything the plugin has published on request.

    The first part goes in the log as things happen, through Trace.lua. The second is the
    report the Save Diagnostics menu item writes, which does not depend on tracing being on.

    Everything here reads and nothing writes to the catalog.
]]

local LrApplication = import 'LrApplication'
local LrPathUtils = import 'LrPathUtils'
local LrSystemInfo = import 'LrSystemInfo'
local LrTasks = import 'LrTasks'

local pluginLoad = require 'PluginModuleLoader'
local Albums = pluginLoad 'lib/Albums'
local Assets = pluginLoad 'lib/Assets'
local JSON = pluginLoad 'lib/JSON'
local Leftovers = pluginLoad 'lib/Leftovers'
local LogFile = pluginLoad 'lib/LogFile'
local Trace = pluginLoad 'lib/Trace'

local M = {}

--- How many selected photos the report describes.
local MAX_SELECTED = 50
--- How many photos holding an identifier outside any collection the report describes.
local MAX_LOOSE = 2000

--- Call a function that reads from Lightroom, or get nil when it raises.
local function attempt(fn, ...)
    local ok, value = LrTasks.pcall(fn, ...)
    if ok then
        return value
    end
    return nil
end

--- What Lightroom knows about photos beyond the plugin's own fields.
---
--- A virtual copy starts with its master's plug-in metadata, so two photos can name one asset.
--- The UUID against the recorded owner is what tells them apart.
---
--- @param catalog LrCatalog The active catalog
--- @param photos table Array of LrPhoto
--- @return table Keyed by LrPhoto: {uuid, isVirtualCopy, masterPhoto}, the last only for a copy
local function metadata(catalog, photos)
    local known = #photos > 0 and attempt(function()
        return catalog:batchGetRawMetadata(photos, { 'uuid', 'isVirtualCopy', 'masterPhoto' })
    end) or {}
    for _, raw in pairs(known) do
        -- Lightroom gives a photo that is not a copy as its own master.
        raw.masterPhoto = raw.isVirtualCopy and raw.masterPhoto or nil
    end
    return known
end

--- Describe photos: the asset each has, what each collection publishing it names, and what it
--- is a virtual copy of.
---
--- @param catalog LrCatalog The active catalog
--- @param index table An index from `Albums.buildIndex`
--- @param photos table Array of LrPhoto
--- @return table Array of plain tables, one for each photo in order
local function describe(catalog, index, photos)
    local known = metadata(catalog, photos)
    local masters = {}
    for _, photo in ipairs(photos) do
        local master = known[photo] and known[photo].masterPhoto
        if master then
            table.insert(masters, master)
        end
    end
    local knownMasters = metadata(catalog, masters)

    local lines = {}
    for _, photo in ipairs(photos) do
        -- As recorded, since what the plugin makes of it can be told from the rest of the line.
        local asset, owner = Assets.recorded(photo)
        local line = { photo = photo.localIdentifier, asset = asset, owner = owner, entries = {} }
        for _, entry in ipairs(Albums.entries(index, photo)) do
            table.insert(line.entries, {
                collection = entry.collection.localIdentifier,
                asset = entry.remoteId,
                edited = attempt(function() return entry.publishedPhoto:getEditedFlag() end),
            })
        end
        local raw = known[photo] or {}
        line.uuid = raw.uuid
        line.virtualCopy = raw.isVirtualCopy
        local master = raw.masterPhoto
        if master then
            line.master = {
                photo = master.localIdentifier,
                asset = (Assets.recorded(master)),
                uuid = (knownMasters[master] or {}).uuid,
                published = #Albums.entries(index, master) > 0,
            }
        end
        table.insert(lines, line)
    end
    return lines
end

--- Trace the photos an operation is about to act on, as they are before it does.
---
--- @param name string What the lines are, such as 'publish.photo'
--- @param catalog LrCatalog The active catalog
--- @param index table An index from `Albums.buildIndex`
--- @param photos table Array of LrPhoto
--- @param extra function|nil Called with a photo, returns fields to add to its line
function M.tracePhotos(name, catalog, index, photos, extra)
    if not Trace.enabled() then
        return
    end
    for i, line in ipairs(attempt(describe, catalog, index, photos) or {}) do
        for key, value in pairs(extra and extra(photos[i]) or {}) do
            line[key] = value
        end
        Trace.log(name, line)
    end
end

--- Trace what the catalog made of an identifier Lightroom named.
---
--- A removal names assets, and everything it does next follows from which photo each one was
--- taken for and whether anything else still publishes that photo.
---
--- @param name string What the line is, such as 'removal.photo'
--- @param catalog LrCatalog The active catalog
--- @param index table An index from `Albums.buildIndex`
--- @param collectionId number|nil The collection it is being removed from
--- @param photoID string The identifier Lightroom named
function M.traceNamed(name, catalog, index, collectionId, photoID)
    Trace.log(name, function()
        local photo = Albums.photoFor(index, photoID)
        local line = photo and describe(catalog, index, { photo })[1] or {}
        line.photoID = photoID
        line.collection = collectionId
        line.elsewhere = photo and Albums.isPublishedElsewhere(index, photo, collectionId)
        return line
    end)
end

--- Trace what Lightroom handed a collection callback.
---
--- Some of what it passes is undocumented, `photoIds` on a deletion among it, so every field
--- that is there is logged and not only the ones the plugin reads.
---
--- @param name string What the line is, such as 'collection.delete'
--- @param info table The callback's info table
function M.traceInfo(name, info)
    Trace.log(name, function()
        local line = {}
        -- Asked for by name as well, since they may not be there to be walked over.
        local keys = { name = true, remoteId = true, photoIds = true, publishedCollection = true,
            isDefaultCollection = true }
        for key in pairs(info) do
            keys[key] = true
        end
        for key in pairs(keys) do
            local value = info[key]
            if type(value) == 'table' and key ~= 'photoIds' then
                -- A Lightroom object raises when asked for a field it does not have.
                local identifier = attempt(function() return value.localIdentifier end)
                value = identifier and { localIdentifier = identifier } or tostring(value)
            end
            line[key] = value
        end
        return line
    end)
end

--- The plugin's version, when it was built by the release script.
local function pluginVersion()
    local ok, build = pcall(require, 'BuildInfo')
    return ok and build.version .. ' (' .. build.sha .. ')' or 'unreleased'
end

--- Describe everything the plugin has published, as the catalog has it now.
---
--- Every collection with its published photos, the photos in a collection that have no
--- published photo, the photos that hold an identifier while no collection publishes them,
--- and whichever photos are selected.
---
--- @param catalog LrCatalog The active catalog
--- @param add function Called with a name and a plain table for each line
local function walk(catalog, add)
    add('snapshot', {
        plugin = pluginVersion(),
        lightroom = attempt(LrApplication.versionString),
        system = attempt(LrSystemInfo.osVersion),
        tracing = Trace.enabled(),
        leftovers = Leftovers.list(catalog),
    })

    local index = Albums.buildIndex(catalog)
    local published, seen = {}, {}
    for _, service in ipairs(catalog:getPublishServices(_PLUGIN.id)) do
        for _, collection in ipairs(Albums.allCollections(service)) do
            local publishedPhotos = collection:getPublishedPhotos()
            local hasPublished = {}
            for _, publishedPhoto in ipairs(publishedPhotos) do
                local photo = publishedPhoto:getPhoto()
                hasPublished[photo.localIdentifier] = true
                if not seen[photo.localIdentifier] then
                    seen[photo.localIdentifier] = true
                    table.insert(published, photo)
                end
            end
            -- Photos in the collection that have not been published through it yet.
            local waiting = {}
            for _, photo in ipairs(attempt(function() return collection:getPhotos() end) or {}) do
                if not hasPublished[photo.localIdentifier] then
                    table.insert(waiting, photo.localIdentifier)
                end
            end
            add('snapshot.collection', {
                collection = collection.localIdentifier,
                name = collection:getName(),
                service = attempt(function() return service:getName() end),
                default = Albums.isDefaultCollection(collection),
                smart = attempt(function() return collection:isSmartCollection() end),
                album = collection:getRemoteId(),
                published = #publishedPhotos,
                waiting = waiting,
            })
        end
    end
    for _, line in ipairs(describe(catalog, index, published)) do
        add('snapshot.published', line)
    end

    -- Exported and never published, left behind by a deleted collection, or a virtual copy
    -- that was handed its master's identifier.
    local loose = {}
    for _, photo in ipairs(catalog:findPhotosWithProperty(_PLUGIN.id, Assets.PROP_IDENTIFIER)) do
        if not seen[photo.localIdentifier] and #loose < MAX_LOOSE then
            table.insert(loose, photo)
        end
    end
    for _, line in ipairs(describe(catalog, index, loose)) do
        add('snapshot.unpublished', line)
    end

    -- So that a question about one photo has an answer even when nothing above mentions it.
    -- With nothing selected, getTargetPhotos answers with the whole filmstrip.
    local selected = {}
    for i, photo in ipairs(catalog:getTargetPhoto() and catalog:getTargetPhotos() or {}) do
        if i <= MAX_SELECTED then
            table.insert(selected, photo)
        end
    end
    for _, line in ipairs(describe(catalog, index, selected)) do
        add('snapshot.selected', line)
    end
end

--- Copy the end of a file into an open one.
local function append(out, title, path)
    out:write('\n# ', title, ': ', path, '\n')
    local file = io.open(path, 'r')
    if not file then
        out:write('# There is none.\n')
        return
    end
    file:seek('set', math.max(0, file:seek('end') - LogFile.MAX_BYTES))
    out:write(file:read('*a'))
    file:close()
end

--- Write the report: what the plugin has published, and the log.
---
--- Raises when the file cannot be written, which the caller tells the user.
---
--- @param catalog LrCatalog The active catalog
--- @param directory string The folder to write it in
--- @return string The report's path
function M.writeReport(catalog, directory)
    local path = LrPathUtils.child(directory,
        'ApplePhotosPublisher-diagnostics-' .. os.date('%Y%m%d-%H%M%S') .. '.txt')
    local out = assert(io.open(path, 'w'))
    out:write('# Apple Photos Publisher diagnostics\n')
    local function add(name, fields)
        out:write(name, ' ', JSON.encode(fields), '\n')
    end
    -- The log is worth having even when the catalog cannot be read to the end.
    local ok, err = LrTasks.pcall(walk, catalog, add)
    if not ok then
        add('snapshot.failed', { error = tostring(err) })
    end
    append(out, 'Earlier log', LogFile.earlierPath())
    append(out, 'Log', LogFile.path())
    assert(out:close())
    return path
end

return M
