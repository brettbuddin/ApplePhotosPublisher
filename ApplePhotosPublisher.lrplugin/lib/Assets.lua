--[[
    Assets

    The one Apple Photos asset a photo has.

    The asset belongs to the photo, not to the collection that published it. Lightroom keeps
    its own identifier per published photo per collection, and those are mirrors of this one:
    the panel's menus and the removal callbacks read them, so they are kept in step, but this
    is the value that decides which asset a photo is.

    Treating the per-collection identifier as the truth is what let two collections disagree
    about the same photo. Publishing replaced the asset and pointed only the collection being
    published at the replacement, so a photo published by two collections ended up with two
    assets, each collection sure it held the right one, and neither able to see the other.

    Lightroom copies what is recorded here onto a virtual copy, which has no asset until it is
    published itself. So the photo it was recorded for is recorded with it, and an identifier
    that came from another photo does not count. `Albums.assetOf` is the one to ask when
    deciding anything: it also settles the ones recorded before that was kept.
]]

local pluginLoad = require 'PluginModuleLoader'
local Catalog = pluginLoad 'lib/Catalog'
local Time = pluginLoad 'lib/Time'
local Trace = pluginLoad 'lib/Trace'

local M = {}

--- Plugin metadata key for the Apple Photos localIdentifier.
M.PROP_IDENTIFIER = 'photosLocalIdentifier'
--- Plugin metadata key for the last sync timestamp.
M.PROP_SYNC_DATE = 'photosSyncDate'
--- Plugin metadata key for the UUID of the photo the identifier was recorded for.
M.PROP_OWNER = 'photosAssetOwner'

--- A plugin metadata value, treating empty as absent.
local function property(photo, key)
    local value = photo:getPropertyForPlugin(_PLUGIN, key)
    if value == '' then
        return nil
    end
    return value
end

-- UUIDs already asked for, by localIdentifier. A photo keeps its UUID, and the plugin asks for
-- the same ones several times over a publish.
local uuids = {}

local function uuidOf(photo)
    local key = photo.localIdentifier
    if not uuids[key] then
        uuids[key] = photo:getRawMetadata('uuid')
    end
    return uuids[key]
end

--- What is recorded on a photo, whoever it was recorded for.
--- @param photo LrPhoto
--- @return string|nil The identifier
--- @return string|nil The UUID of the photo it was recorded for, or nil from before that was kept
function M.recorded(photo)
    return property(photo, M.PROP_IDENTIFIER), property(photo, M.PROP_OWNER)
end

--- The asset recorded for this photo, or nil when it has none or only its master's.
--- @param photo LrPhoto
--- @return string|nil
--- @return boolean Whether it is known to be this photo's own. It is not for an identifier from
---     before the owner was kept, which a virtual copy may have been handed.
function M.identifier(photo)
    local identifier, owner = M.recorded(photo)
    if not identifier or not owner then
        return identifier, false
    end
    if owner ~= uuidOf(photo) then
        return nil, false
    end
    return identifier, true
end

--- Whether a photo is a virtual copy or has any, so that what is recorded on it with no owner
--- may be another photo's.
--- @param photo LrPhoto
--- @return boolean
function M.hasCopies(photo)
    return photo:getRawMetadata('isVirtualCopy') == true
        or (photo:getRawMetadata('countVirtualCopies') or 0) > 0
end

--- Record the asset each of these photos now has, in one transaction.
---
--- Through the private gate, which stays off the undo stack and does not mark the photos as
--- changed. An ordinary write here dirties every photo in the batch for every collection
--- publishing it, which is how published photos used to trickle back into "needs
--- publishing" straight after a successful publish. Photos whose asset did not change are
--- left alone for the same reason: the timestamp alone was enough to keep it happening.
---
--- Raises when the catalog cannot be written to, having changed nothing.
---
--- @param catalog LrCatalog The active catalog
--- @param updates table Array of {photo, identifier}
--- @return number How many photos were written
function M.record(catalog, updates)
    local pending = {}
    for _, update in ipairs(updates) do
        if update.identifier and M.recorded(update.photo) ~= update.identifier then
            table.insert(pending, update)
        end
    end
    if #pending == 0 then
        return 0
    end

    for _, update in ipairs(pending) do
        Trace.log('asset.record', function()
            return {
                photo = update.photo.localIdentifier,
                from = M.recorded(update.photo),
                to = update.identifier,
            }
        end)
        -- Asked for ahead of the write, which should hold the catalog no longer than it must.
        uuidOf(update.photo)
    end

    local now = Time.nowISO8601()
    Catalog.privateWrite(catalog, 'Record assets', function()
        for _, update in ipairs(pending) do
            update.photo:setPropertyForPlugin(_PLUGIN, M.PROP_IDENTIFIER, update.identifier)
            update.photo:setPropertyForPlugin(_PLUGIN, M.PROP_OWNER, uuidOf(update.photo))
            update.photo:setPropertyForPlugin(_PLUGIN, M.PROP_SYNC_DATE, now)
        end
    end)
    return #pending
end

--- Forget the assets these photos had, because they are no longer in Photos.
---
--- Leaving the identifier behind would offer it for reuse on the next publish, and reusing
--- an asset that has been deleted cannot be recovered from in the same run: the render was
--- skipped on the strength of it, so there is no file to fall back to.
---
--- @param catalog LrCatalog The active catalog
--- @param photos table Array of LrPhoto
--- @return number How many photos were cleared
function M.forget(catalog, photos)
    if #photos == 0 then
        return 0
    end
    for _, photo in ipairs(photos) do
        Trace.log('asset.forget', function()
            return { photo = photo.localIdentifier, from = M.recorded(photo) }
        end)
    end

    Catalog.privateWrite(catalog, 'Forget assets', function()
        for _, photo in ipairs(photos) do
            photo:setPropertyForPlugin(_PLUGIN, M.PROP_IDENTIFIER, nil)
            photo:setPropertyForPlugin(_PLUGIN, M.PROP_OWNER, nil)
            photo:setPropertyForPlugin(_PLUGIN, M.PROP_SYNC_DATE, nil)
        end
    end)
    return #photos
end

return M
