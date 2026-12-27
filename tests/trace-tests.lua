-- Run from the repository root. No Lightroom or Photos access is required.
--
-- Covers what is logged when looking into a problem: that it can be read back, that it says
-- what is needed to tell a virtual copy from its master, and the report made from it.

local ROOT = 'ApplePhotosPublisher.lrplugin/'

local base = os.tmpname()
os.remove(base)
local logs = base .. '/home/Library/Logs/Adobe/Lightroom/LrClassicLogs'
assert(os.execute('mkdir -p "' .. logs .. '" "' .. base .. '/desktop"'))

local clock = 100
local prefs = { traceLogging = true }
local modules = {
    LrPrefs = { prefsForPlugin = function() return prefs end },
    LrTasks = { pcall = pcall },
    LrDate = { currentTime = function() return clock end },
    LrPathUtils = {
        child = function(parent, child) return parent .. '/' .. child end,
        getStandardFilePath = function(name) return base .. '/' .. name end,
    },
    LrFileUtils = {},
    LrApplication = { versionString = function() return '14.1' end },
    LrSystemInfo = { osVersion = function() return 'macOS 27.3' end },
    LrView = { bind = function(key) return { bound = key } end },
}
function import(name) return assert(modules[name], name) end
_PLUGIN = { id = 'org.buddin.lrphotossync' }

local lines = {}
local loaded = {
    ['lib/Logger'] = {
        enable = function() end,
        info = function() end,
        error = function() end,
        trace = function(_, line) table.insert(lines, line) end,
    },
    ['lib/Time'] = { nowISO8601 = function() return '2026-12-27T12:00:00Z' end },
    ['lib/Importer'] = { STATUS_SUCCESS = 'success' },
}
local function load(name)
    if not loaded[name] then loaded[name] = dofile(ROOT .. name .. '.lua') end
    return loaded[name]
end
package.loaded.PluginModuleLoader = load

local function readFile(path)
    local file = assert(io.open(path, 'r'))
    local content = file:read('*a')
    file:close()
    return content
end
--- The last line logged under a name, or in a text.
local function last(name, text)
    local found
    for line in (text or table.concat(lines, '\n')):gmatch('[^\n]+') do
        if line:find(name .. ' ', 1, true) == 1 then found = line end
    end
    return assert(found, 'no ' .. name)
end
local function has(line, part) assert(line:find(part, 1, true), line) end

-- Encoding.

local encode = load('lib/JSON').encode
assert(encode('a "quoted"\\ line\n\ttab\1') == '"a \\"quoted\\"\\\\ line\\n\\ttab\\u0001"')
-- Letters outside ASCII are left whole. A UTF-8 locale counts the second byte of É as a
-- control character, and Lightroom's locale is not ours to choose.
local locale = os.setlocale()
os.setlocale('en_US.UTF-8')
assert(encode('\195\137t\195\169') == '"\195\137t\195\169"')
assert(encode('\0\127') == '"\\u0000\\u007f"')
os.setlocale(locale)
assert(encode({ 'a', 2, true, false }) == '["a",2,true,false]' and encode({}) == '[]')
assert(encode({ b = 1, a = { c = 'x' } }) == '{"a":{"c":"x"},"b":1}', 'keys are in order')
assert(encode(1.5) == '1.5' and encode(12345678) == '12345678')
assert(encode(0 / 0) == 'null' and encode(math.huge) == 'null' and encode(nil) == 'null')
assert(encode(print):find('^"function'))
-- A Lightroom object passed in by mistake can refer to itself. It has to stop.
local loop = { name = 'loop' }
loop.self = loop
has(encode(loop), '"<nested>"')
print('PASS: values are written as JSON, in order, and a loop ends')

-- Lines.

local Trace = load 'lib/Trace'
Trace.log('plain', { n = 1 })
assert(last('plain') == 'plain {"n":1}')
Trace.log('asked', function() return { n = 2 } end)
assert(last('asked') == 'asked {"n":2}')
Trace.log('refused', function() error('not in a task', 0) end)
assert(last('refused') == 'refused {"unreadable":"not in a task"}', 'and nothing is raised')

local finish = Trace.start('catalog.write', { what = 'record assets' })
assert(last('catalog.write.start') == 'catalog.write.start {"what":"record assets"}')
clock = clock + 1.5
finish({ answer = 'aborted' })
assert(last('catalog.write.end')
    == 'catalog.write.end {"answer":"aborted","seconds":1.5,"what":"record assets"}')
prefs.traceLogging = false
local before = #lines
Trace.start('catalog.write', {})({ answer = 'executed' })
assert(#lines == before)
prefs.traceLogging = true
print('PASS: lines say what they are about, how long it took and what came of it')

-- What is said about the catalog.

local nextId = 0
local function newPhoto(asset, uuid, master)
    nextId = nextId + 1
    local photo = { localIdentifier = nextId, asset = asset, uuid = uuid, master = master }
    -- As Lightroom has it: a virtual copy is handed what is recorded on its master.
    local owner = asset and (master and master.uuid or uuid)
    function photo:getPropertyForPlugin(_, key)
        return ({ photosLocalIdentifier = self.asset, photosAssetOwner = owner })[key]
    end
    function photo:getRawMetadata(key)
        return ({ uuid = self.uuid, isVirtualCopy = self.master ~= nil, countVirtualCopies = 0 })[key]
    end
    return photo
end
local function newPublishedPhoto(photo, remoteId, edited)
    local published = {}
    function published:getPhoto() return photo end
    function published:getRemoteId() return remoteId end
    function published:getEditedFlag() return edited == true end
    return published
end
local function newCollection(name, publishedPhotos, members, remoteId)
    nextId = nextId + 1
    local collection = { localIdentifier = nextId }
    function collection:getName() return name end
    function collection:getRemoteId() return remoteId end
    function collection:getPublishedPhotos() return publishedPhotos end
    function collection:getPhotos() return members end
    function collection:isSmartCollection() return false end
    function collection:getCollectionInfoSummary() return { isDefaultCollection = false } end
    return collection
end

-- A master in an album, its virtual copy carrying the same identifier and published nowhere,
-- a photo waiting in the collection to be published, and one exported long ago.
local master = newPhoto('asset-1', 'UUID-MASTER')
local copy = newPhoto('asset-1', 'UUID-COPY', master)
local waiting = newPhoto(nil, 'UUID-WAITING')
local exported = newPhoto('asset-9', 'UUID-EXPORTED')
local family = newCollection('Family "2026"',
    { newPublishedPhoto(master, 'asset-1', true) }, { master, waiting }, 'album-1')
local catalog = { leftoverCopies = 'old-1 old-2' }
function catalog:getPublishServices()
    return { { getName = function() return 'Apple Photos' end,
        getChildCollections = function() return { family } end } }
end
function catalog:getPropertyForPlugin(_, key) return self[key] end
function catalog:batchGetRawMetadata(photos)
    local found = {}
    for _, photo in ipairs(photos) do
        -- As Lightroom has it: a photo that is not a copy is its own master.
        found[photo] = { uuid = photo.uuid, isVirtualCopy = photo.master ~= nil,
            masterPhoto = photo.master or photo }
    end
    return found
end
-- A second copy, made after the master was published and carrying nothing, is selected.
local bare = newPhoto(nil, 'UUID-BARE', master)
local selection = { bare }
function catalog:getTargetPhoto() return selection[1] end
-- As the SDK has it: the whole filmstrip when nothing is selected.
function catalog:getTargetPhotos() return selection[1] and selection or { exported, waiting } end
function catalog:findPhotosWithProperty(pluginId, field)
    assert(pluginId == _PLUGIN.id and field == 'photosLocalIdentifier')
    return { master, copy, exported }
end

local Diagnostics = load 'lib/Diagnostics'
local index = load('lib/Albums').buildIndex(catalog)
local familyId, masterId = family.localIdentifier, master.localIdentifier
local familyEntry = '"entries":[{"asset":"asset-1","collection":' .. familyId .. ',"edited":true}]'
local masterFields = '"master":{"asset":"asset-1","photo":' .. masterId
    .. ',"published":true,"uuid":"UUID-MASTER"}'

Diagnostics.tracePhotos('publish.photo', catalog, index, { copy, master }, function(photo)
    return { reuse = photo == master }
end)
assert(last('publish.photo') == 'publish.photo {"asset":"asset-1",' .. familyEntry .. ',"owner":"UUID-MASTER","photo":'
    .. masterId .. ',"reuse":true,"uuid":"UUID-MASTER","virtualCopy":false}', last('publish.photo'))
assert(lines[#lines - 1] == 'publish.photo {"asset":"asset-1","entries":[],' .. masterFields
    .. ',"owner":"UUID-MASTER","photo":' .. copy.localIdentifier .. ',"reuse":false,"uuid":"UUID-COPY","virtualCopy":true}',
    lines[#lines - 1])

-- A catalog that cannot be asked about its photos costs those fields, not the line.
local batch = catalog.batchGetRawMetadata
catalog.batchGetRawMetadata = function() error('not in a task') end
Diagnostics.tracePhotos('publish.photo', catalog, index, { master })
assert(last('publish.photo') == 'publish.photo {"asset":"asset-1",' .. familyEntry .. ',"owner":"UUID-MASTER","photo":'
    .. masterId .. '}', last('publish.photo'))
catalog.batchGetRawMetadata = batch

-- An identifier Lightroom named, and one that nothing in the catalog has.
Diagnostics.traceNamed('removal.photo', catalog, index, familyId, 'asset-1')
has(last('removal.photo'), '"elsewhere":false,' .. familyEntry .. ',"owner":"UUID-MASTER","photo":' .. masterId
    .. ',"photoID":"asset-1"')
Diagnostics.traceNamed('removal.photo', catalog, index, familyId, 'gone')
assert(last('removal.photo') == 'removal.photo {"collection":' .. familyId .. ',"photoID":"gone"}')

-- What Lightroom hands a callback. Its objects raise when asked for a field they lack.
local strict = setmetatable({}, { __index = function(_, key) error('no field ' .. key) end })
Diagnostics.traceInfo('collection.delete', { name = 'Family', photoIds = { 'asset-1', 'asset-2' },
    publishedCollection = family, publishService = strict, surprise = 7 })
local info = last('collection.delete')
has(info, '"name":"Family","photoIds":["asset-1","asset-2"],"publishService":"table: ')
has(info, '"publishedCollection":{"localIdentifier":' .. familyId .. '},"surprise":7}')
Diagnostics.traceInfo('collection.delete', nil)
has(last('collection.delete'), '"unreadable"')
print('PASS: photos are logged with their asset, their collections and what they are a copy of')

-- The report. It does not need tracing to be on.

prefs.traceLogging = false
local function write(name, text)
    local file = assert(io.open(logs .. '/' .. name, 'w'))
    file:write(text)
    file:close()
end
write('ApplePhotosPublisher.log', 'the plugin said this\n')
before = #lines
local path = Diagnostics.writeReport(catalog, base .. '/desktop')
assert(#lines == before, 'and none of it goes in the log')
assert(path:find('/desktop/ApplePhotosPublisher%-diagnostics%-%d+%-%d+%.txt$'), path)
local report = readFile(path)
assert(last('snapshot', report) == 'snapshot {"leftovers":["old-1","old-2"],"lightroom":"14.1",'
    .. '"plugin":"unreleased","system":"macOS 27.3","tracing":false}', last('snapshot', report))
assert(last('snapshot.collection', report) == 'snapshot.collection {"album":"album-1","collection":'
    .. familyId .. ',"default":false,"name":"Family \\"2026\\"","published":1,"service":"Apple Photos",'
    .. '"smart":false,"waiting":[' .. waiting.localIdentifier .. ']}', last('snapshot.collection', report))
has(last('snapshot.published', report), familyEntry .. ',"owner":"UUID-MASTER","photo":' .. masterId)
has(last('snapshot.unpublished', report), '"asset":"asset-9"')
has(report, 'snapshot.unpublished {"asset":"asset-1","entries":[],' .. masterFields
    .. ',"owner":"UUID-MASTER","photo":'
    .. copy.localIdentifier)
-- A copy that carries no identifier, which nothing else would have mentioned.
assert(last('snapshot.selected', report) == 'snapshot.selected {"entries":[],' .. masterFields
    .. ',"photo":' .. bare.localIdentifier .. ',"uuid":"UUID-BARE","virtualCopy":true}',
    last('snapshot.selected', report))
has(report, '# Earlier log: ' .. logs .. '/ApplePhotosPublisher.old.log\n# There is none.\n')
has(report, '# Log: ' .. logs .. '/ApplePhotosPublisher.log\nthe plugin said this\n')

-- With nothing selected, the filmstrip is not passed off as a selection. Of a long log, the
-- end is what is wanted.
selection = {}
write('ApplePhotosPublisher.old.log', 'the start' .. string.rep('x', 40))
load('lib/LogFile').MAX_BYTES = 40
report = readFile(Diagnostics.writeReport(catalog, base .. '/desktop'))
assert(not report:find('snapshot.selected', 1, true) and not report:find('the start', 1, true))
has(report, '.old.log\n' .. string.rep('x', 40) .. '\n# Log')

-- A catalog that fails partway still leaves what came before it, and the log.
family.getPublishedPhotos = function() error('the catalog went away', 0) end
report = readFile(Diagnostics.writeReport(catalog, base .. '/desktop'))
has(report, 'snapshot.failed {"error":"the catalog went away"}')
has(report, 'the plugin said this')
assert(not pcall(Diagnostics.writeReport, catalog, base .. '/nowhere'),
    'a report that cannot be written says so')
print('PASS: the report has what is published, whatever is selected and the log')

-- The setting, in the Plug-in Manager.
local section = dofile(ROOT .. 'PluginInfoProvider.lua').sectionsForBottomOfDialog(setmetatable({}, {
    __index = function(_, kind) return function(_, contents) contents.kind = kind return contents end end,
}))[1]
assert(section.bind_to_object == prefs)
assert(section[1][1].kind == 'checkbox' and section[1][1].value.bound == 'traceLogging')
assert(dofile(ROOT .. 'Info.lua').LrPluginInfoProvider == 'PluginInfoProvider.lua')
print('PASS: the Plug-in Manager has the setting')

os.execute('rm -rf "' .. base .. '"')
