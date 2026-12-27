--[[
    Photos Metadata Definition

    Defines custom metadata fields stored per-photo in the Lightroom catalog.
    These fields track the Apple Photos local identifier and sync timestamp,
    replacing the external SQLite database approach.

    Fields:
      - photosLocalIdentifier: The Apple Photos localIdentifier for this photo
      - photosSyncDate: When this photo was last synced to Apple Photos
      - photosAssetOwner: The UUID of the photo the identifier was recorded for. Lightroom
        copies these fields onto a virtual copy, and this is what tells the copy that the
        identifier is its master's. It has no title, which keeps it out of the Metadata panel.

    The first two are shown there and cannot be edited: the plugin deletes assets by them.

    Schema versions:
      - 2: added photosAssetOwner. Lightroom carries the other values over by itself.
]]

return {
    metadataFieldsForPhotos = {
        {
            id = 'photosLocalIdentifier',
            title = 'Photos Identifier',
            dataType = 'string',
            readOnly = true,
            searchable = true,
            browsable = true,
        },
        {
            id = 'photosSyncDate',
            title = 'Photos Sync Date',
            dataType = 'string',
            readOnly = true,
            searchable = true,
            browsable = true,
        },
        {
            id = 'photosAssetOwner',
            dataType = 'string',
        },
    },
    schemaVersion = 2,
}
