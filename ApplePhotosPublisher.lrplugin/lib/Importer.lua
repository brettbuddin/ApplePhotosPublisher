--[[
    Importer

    Wrapper for the Apple Photos Publisher for Lightroom Classic helper app. Provides functions to:
      - Import multiple photos in a batch
      - Delete photos from Apple Photos by identifier

    The binary outputs XML which is parsed and returned as Lua tables.
]]

local LrDate = import 'LrDate'
local LrFileUtils = import 'LrFileUtils'
local LrPathUtils = import 'LrPathUtils'
local LrTasks = import 'LrTasks'
local LrXml = import 'LrXml'

local pluginLoad = require 'PluginModuleLoader'
local Shell = pluginLoad 'lib/Shell'
local Trace = pluginLoad 'lib/Trace'
local XML = pluginLoad 'lib/XML'

local logger = pluginLoad 'lib/Logger'

local M = {}

local STATUS_SUCCESS = 'success'
local STATUS_ERROR = 'error'

--- Error codes the importer returns when it lacks access to the Photos
--- library. macOS only prompts for Photos access once, so these all need the
--- user to change the setting in System Settings and deserve a dialog rather
--- than a per-photo failure message.
local AUTHORIZATION_ERROR_CODES = {
    READ_AUTH_DENIED = true,
    WRITE_AUTH_DENIED = true,
    WRITE_AUTH_LIMITED = true,
    WRITE_AUTH_RESTRICTED = true,
}

--- Error code the helper returns when the user dismissed the macOS confirmation dialog.
--- Deleting an album always raises that dialog, so a refusal is an ordinary
--- outcome and has to be worded differently from a fault.
local USER_CANCELLED = 'USER_CANCELLED'

--- Error code the helper returns for a photo whose reusable asset has been deleted in
--- Photos, leaving a skipped render with nothing to import.
local REUSE_MISSING = 'REUSE_MISSING'

--- Error code the helper returns when an album has been deleted in Photos.
local ALBUM_NOT_FOUND = 'ALBUM_NOT_FOUND'

--- Error code the helper returns when Photos holds too few of the photos it was asked about
--- to be the library they were published to.
local LIBRARY_NOT_RECOGNIZED = 'LIBRARY_NOT_RECOGNIZED'

--- Names for the signals a crashed importer is likely to die from.
local SIGNAL_NAMES = {
    [1] = 'SIGHUP',
    [2] = 'SIGINT',
    [3] = 'SIGQUIT',
    [4] = 'SIGILL',
    [5] = 'SIGTRAP',
    [6] = 'SIGABRT',
    [7] = 'SIGEMT',
    [8] = 'SIGFPE',
    [9] = 'SIGKILL',
    [10] = 'SIGBUS',
    [11] = 'SIGSEGV',
    [12] = 'SIGSYS',
    [13] = 'SIGPIPE',
    [14] = 'SIGALRM',
    [15] = 'SIGTERM',
}

--- Describe a signal number as "N (NAME)" when the name is known.
--- @param signal number The signal number
--- @return string
local function describeSignal(signal)
    local name = SIGNAL_NAMES[signal]
    if name then
        return tostring(signal) .. ' (' .. name .. ')'
    end
    return tostring(signal)
end

--- Describe the status returned by LrTasks.execute in human terms.
---
--- On macOS, LrTasks.execute returns the raw wait status from system(3)
--- rather than a plain exit code. The command runs under /bin/sh, so the
--- status normally encodes the shell's exit code in the high byte. This is
--- only the launcher's status; helper signals come from the monitor record.
---
--- @param status number The raw status from LrTasks.execute
--- @return string A description such as "exit code 1" or "killed by signal 6 (SIGABRT)"
local function describeExitStatus(status)
    if type(status) ~= 'number' then
        return 'status ' .. tostring(status)
    end

    local high = math.floor(status / 256)
    local low = status % 256
    local lowSignal = low % 128 -- bit 0x80 marks a core dump

    if lowSignal ~= 0 then
        return 'killed by signal ' .. describeSignal(lowSignal)
    end

    local exitCode = high
    if exitCode == 126 then
        return 'exit code 126 (binary found but could not be executed)'
    elseif exitCode == 127 then
        return 'exit code 127 (binary not found)'
    end
    return 'exit code ' .. tostring(exitCode)
end

--- Require a known, successful process exit before accepting success XML.
--- @param result table The parsed result table (modified in place)
--- @param launchStatus number The raw status of the launcher, not the helper
--- @param output string|nil The raw command output
--- @param diagnostics string The helper's stderr and launch errors
--- @param termination table|nil The monitor's validated termination record
local function checkProcessResult(result, launchStatus, output, diagnostics, termination)
    local helper = 'Apple Photos Publisher for Lightroom Classic'
    if termination and termination.state == 'signaled' then
        result.errorCode = 'HELPER_CRASHED'
        result.errorMessage = helper .. ' was killed by signal ' .. describeSignal(termination.signal)
            .. ' (raw status ' .. tostring(termination.rawStatus) .. ').'
    elseif termination and termination.state == 'exited' and termination.exitCode ~= 0 then
        local detail = helper .. ' exited with code ' .. tostring(termination.exitCode)
            .. ' (raw status ' .. tostring(termination.rawStatus) .. ').'
        if result.status == STATUS_ERROR and result.errorMessage then
            result.errorMessage = result.errorMessage .. '\n' .. detail
        else
            result.errorCode = 'HELPER_EXIT_FAILED'
            result.errorMessage = detail
        end
    elseif termination and termination.state == 'exited' then
        if result.status then return end
        result.errorCode = 'PARSE_ERROR'
        result.errorMessage = helper .. ' exited with code 0 but did not return valid XML.'
    elseif termination and termination.state == 'startupFailed' then
        result.errorCode = 'LAUNCH_FAILED'
        result.errorMessage = helper .. ' failed before its startup handshake completed. '
            .. 'The helper\'s exit status is unavailable.'
    else
        result.errorCode = 'MONITOR_FAILED'
        result.errorMessage = 'Could not determine how ' .. helper .. ' terminated (launcher '
            .. describeExitStatus(launchStatus) .. '). The operation may have completed; check Photos before retrying.'
    end
    result.status = STATUS_ERROR
    if output and output ~= '' then
        result.errorMessage = result.errorMessage .. '\nOutput: ' .. output
    else
        result.errorMessage = result.errorMessage .. '\nThe importer produced no output.'
    end
    if diagnostics and diagnostics ~= '' then
        result.errorMessage = result.errorMessage .. '\nDiagnostics: ' .. diagnostics
    end
end

--- Get the helper app that owns the Photos permission.
--- @return string Path to the helper app
local function getAppPath()
    local pluginPath = _PLUGIN.path
    local binDir = LrPathUtils.child(pluginPath, 'bin')
    return LrPathUtils.child(binDir, 'Apple Photos Publisher for Lightroom Classic.app')
end

--- Launch the helper. Takes and returns what `Shell.executeAppWithOutput` does.
local function launch(appPath, arguments)
    local finish = Trace.start('helper', { arguments = arguments })
    local launchStatus, output, diagnostics, termination =
        Shell.executeAppWithOutput(appPath, arguments)
    -- What it wrote is in the log already.
    finish({ launchStatus = launchStatus, termination = termination })
    return launchStatus, output, diagnostics, termination
end

--- Write an identifier tag only when there is one, since an empty value would read as a
--- real identifier on the other side rather than "never published".
local function optionalTag(builder, name, value)
    if value and value ~= '' then
        builder:tag(name, value)
    end
end

--- Build manifest XML for a batch of photos
--- @param photos table Array of {id, path, previousIdentifier, reuseIdentifier} tables
--- @param album table|nil {identifier, name} target album
--- @return string XML string
local function buildManifestXML(photos, album)
    local builder = LrXml.createXmlBuilder(false)
    builder:beginBlock('manifest')
    if album then
        builder:beginBlock('album')
        optionalTag(builder, 'identifier', album.identifier)
        builder:tag('name', album.name)
        builder:endBlock()
    end
    builder:beginBlock('photos')
    for _, photo in ipairs(photos) do
        builder:beginBlock('photo')
        optionalTag(builder, 'id', photo.id)
        optionalTag(builder, 'path', photo.path)
        optionalTag(builder, 'previousIdentifier', photo.previousIdentifier)
        optionalTag(builder, 'reuseIdentifier', photo.reuseIdentifier)
        builder:endBlock()
    end
    builder:endBlock()
    builder:endBlock()
    return builder:serialize()
end

--- Write a file for the helper to read
--- @param prefix string What the file is called, before a timestamp
--- @param extension string The file extension
--- @param content string The file's content
--- @return string|nil path The written file path, or nil on error
--- @return string|nil err Error message on failure
local function writeHelperFile(prefix, extension, content)
    local tempDir = LrPathUtils.getStandardFilePath('temp')
    local name = prefix .. tostring(LrDate.currentTime()) .. extension
    -- The clock alone does not make a name. Two tasks that get here in the same tick would
    -- share one, and a helper would then delete or sync the other task's list.
    local path = LrFileUtils.chooseUniqueFileName(LrPathUtils.child(tempDir, name))

    local file
    local ok, err = pcall(function()
        -- Closing is what flushes, so a full disk can show up only there. A list cut short
        -- would take photos out of an album.
        file = assert(io.open(path, 'w'))
        assert(file:write(content))
        local closing = file
        file = nil
        assert(closing:close())
    end)

    if not ok then
        if file then
            pcall(file.close, file)
        end
        LrFileUtils.delete(path)
        return nil, tostring(err)
    end

    return path
end

--- Run a helper command on a list of assets, handed over in a file because a large album has
--- more of them than macOS allows on a command line.
--- @param arguments table Command arguments, without the assets
--- @param identifiers table Array of Photos local identifiers
--- @param run function Called with the full arguments; returns the result table
--- @return table Whatever run returned, or an error result
local function withAssetsFile(arguments, identifiers, run)
    local path, err = writeHelperFile('lrphotosimporter_assets_', '.txt',
        table.concat(identifiers, '\n') .. '\n')
    if not path then
        return {
            status = STATUS_ERROR,
            errorCode = 'ASSETS_WRITE_ERROR',
            errorMessage = 'Failed to write the list of photos: ' .. err,
        }
    end
    Trace.log('helper.assets', { command = arguments, identifiers = identifiers })
    table.insert(arguments, '--assets-from')
    table.insert(arguments, path)
    -- The file goes whether or not the helper could be run. LrTasks.pcall because launching
    -- the helper yields.
    local ok, result = LrTasks.pcall(run, arguments)
    LrFileUtils.delete(path)
    if not ok then
        error(result, 0)
    end
    return result
end

--- Read and remove the helper's list of what it put in Photos.
--- @return table {album, assets}: the album the batch went into, or nil when it had none or the
---     helper never got that far, and an array of the assets it imported
local function takeJournal(path)
    local journal = { assets = {} }
    local file = io.open(path, 'r')
    if file then
        -- Whole lines only: a helper that died writing one leaves it without its newline.
        for line in file:read('*a'):gmatch('([^\n]+)\n') do
            local album = line:match('^album (.+)$')
            if album then
                journal.album = album
            else
                table.insert(journal.assets, line)
            end
        end
        file:close()
        LrFileUtils.delete(path)
    end
    return journal
end

--- Import multiple photos into Apple Photos in a single batch.
---
--- We use a manifest XML file to batch all imports into a single CLI invocation
--- rather than calling the importer binary once per photo. This works around a
--- problem in Lightroom's fork/exec machinery where repeated rapid CLI calls
--- cause panics. By encoding all import information (paths, previous identifiers)
--- into one XML manifest, we reduce the interaction to a single process launch.
---
--- The trade-off is that we lose granular progress feedback (the progress bar
--- can't update per-photo) in exchange for reliable imports.
---
--- @param photos table Array of {id, path, previousIdentifier, reuseIdentifier} tables. The path
---     is left out for a reused photo, which has no rendered file.
--- @param album table|nil {identifier, name} album to file the batch into
--- @return table Result table with status, results keyed by id, album, or errorCode/errorMessage.
---     An error also has stranded, the assets the helper imported before it failed, and still
---     has album when the helper had got as far as finding or making one.
function M.importPhotos(photos, album)
    if #photos == 0 and not album then
        return {
            status = STATUS_SUCCESS,
            results = {},
        }
    end

    local manifestPath, writeErr = writeHelperFile('lrphotosimporter_manifest_', '.xml',
        buildManifestXML(photos, album))
    if not manifestPath then
        return {
            status = STATUS_ERROR,
            errorCode = 'MANIFEST_WRITE_ERROR',
            errorMessage = 'Failed to write manifest file: ' .. writeErr,
        }
    end
    logger:info('Written manifest to: ' .. manifestPath)
    logger:info('Manifest contains ' .. #photos .. ' photos')
    Trace.log('helper.album', album or {})
    for _, photo in ipairs(photos) do
        Trace.log('helper.photo', photo)
    end

    local journalPath = manifestPath .. '.journal'
    local appPath = getAppPath()
    logger:info('Launching batch import via Launch Services: ' .. appPath)
    -- LrTasks.pcall, so that the manifest and the journal go even if the launch raises.
    local ok, launchStatus, output, diagnostics, termination = LrTasks.pcall(
        launch, appPath,
        { 'import', '--manifest', manifestPath, '--journal', journalPath })
    LrFileUtils.delete(manifestPath)
    -- Read once, here. Taking it away is also what tells a helper the launcher lost track
    -- of, and which is still running, to stop after the photo it is on.
    local journal = takeJournal(journalPath)
    Trace.log('helper.journal', { album = journal.album, identifiers = journal.assets })
    if not ok then
        -- Nobody is handed these now, so the log is the only record of them.
        if #journal.assets > 0 then
            logger:error('Launching the helper raised after it had imported '
                .. table.concat(journal.assets, ' ') .. ', which are left in Photos')
        end
        error(launchStatus, 0)
    end
    if diagnostics and diagnostics ~= '' then
        logger:info('Batch import diagnostics:\n' .. diagnostics)
    end
    if output and output ~= '' then
        logger:info('Batch import output:\n' .. output)
    end

    local result = XML.parseBatchImportResult(output or '')
    checkProcessResult(result, launchStatus, output, diagnostics, termination)
    if result.status ~= STATUS_SUCCESS then
        result.stranded = journal.assets
        if journal.album and not result.album then
            result.album = {
                identifier = journal.album,
                created = journal.album ~= album.identifier,
            }
        end
    end
    return result
end

--- Delete photos from Apple Photos by identifier.
---
--- We batch all deletes into a single call because PhotoKit prompts the user
--- for confirmation each time a delete is requested. Batching ensures the user
--- sees one confirmation dialog for the entire set rather than one per photo.
---
--- @param identifiers table Array of Photos local identifiers to delete
--- @return table Result table with status, deletedCount/errorCode/errorMessage
function M.deletePhotos(identifiers)
    if #identifiers == 0 then
        return {
            status = STATUS_SUCCESS,
            deletedCount = 0,
        }
    end

    local appPath = getAppPath()
    logger:info('Launching delete via Launch Services: ' .. appPath)

    return withAssetsFile({ 'delete' }, identifiers, function(arguments)
        local launchStatus, output, diagnostics, termination = launch(appPath, arguments)
        if diagnostics and diagnostics ~= '' then
            logger:info('Delete diagnostics:\n' .. diagnostics)
        end
        if output and output ~= '' then
            logger:info('Delete output:\n' .. output)
        end

        local result = XML.parseDeleteResult(output or '')
        checkProcessResult(result, launchStatus, output, diagnostics, termination)
        return result
    end)
end

--- Run a single album operation through the helper.
---
--- Each of these comes from one action in the Publish Services panel, so a launch apiece is
--- acceptable. Batch work rides along in the import manifest instead, to stay inside the
--- single launch that publishing already costs.
---
--- @param label string Description used in the log
--- @param arguments table Command arguments
--- @return table Result table with status, identifier/created or errorCode/errorMessage
local function runCollectionCommand(label, arguments)
    local appPath = getAppPath()
    logger:info('Launching ' .. label .. ' via Launch Services: ' .. appPath)

    local launchStatus, output, diagnostics, termination = launch(appPath, arguments)
    if diagnostics and diagnostics ~= '' then
        logger:info(label .. ' diagnostics:\n' .. diagnostics)
    end
    if output and output ~= '' then
        logger:info(label .. ' output:\n' .. output)
    end

    local result = XML.parseCollectionResult(output or '')
    checkProcessResult(result, launchStatus, output, diagnostics, termination)
    return result
end

--- The name option as one argument. Apart, a name starting with a hyphen reads as an option.
local function nameOption(name)
    return '--name=' .. name
end

--- Find or create the album for a published collection.
--- @param name string The collection's name, used as the album title
--- @param identifier string|nil Album identifier recorded by a previous publish
--- @return table Result table, with identifier and created on success
function M.ensureAlbum(name, identifier)
    local arguments = { 'album', 'ensure', nameOption(name) }
    if identifier and identifier ~= '' then
        table.insert(arguments, '--identifier')
        table.insert(arguments, identifier)
    end
    return runCollectionCommand('album ensure', arguments)
end

--- Rename an album.
function M.renameAlbum(identifier, name)
    return runCollectionCommand('album rename',
        { 'album', 'rename', '--identifier', identifier, nameOption(name) })
end

--- Delete an album, leaving its photos in the library.
--- Raises the macOS confirmation dialog; a refusal returns USER_CANCELLED.
function M.deleteAlbum(identifier)
    return runCollectionCommand('album delete', { 'album', 'delete', '--identifier', identifier })
end

--- Remove photos from an album without deleting them. Silent, no dialog.
function M.removeFromAlbum(identifier, assetIdentifiers)
    if #assetIdentifiers == 0 then
        return { status = STATUS_SUCCESS }
    end

    return withAssetsFile({ 'album', 'remove', '--identifier', identifier }, assetIdentifiers,
        function(arguments) return runCollectionCommand('album remove', arguments) end)
end

--- Set an album's photos to exactly the given set.
--- The repair path for an album that was edited in Photos, and the backfill for one created
--- for a collection whose photos were published before album sync existed.
--- @return table Result table, with `missing`, the assets Photos does not have, on success
function M.syncAlbum(identifier, assetIdentifiers)
    return withAssetsFile({ 'album', 'sync', '--identifier', identifier }, assetIdentifiers,
        function(arguments) return runCollectionCommand('album sync', arguments) end)
end

--- Check that Photos holds at least half of these photos.
---
--- Identifiers only mean something in the library that issued them, so the helper finding
--- few of them is how Photos being on a different library shows up. That fails with
--- LIBRARY_NOT_RECOGNIZED. With nothing to look for there is nothing to conclude, which
--- passes without a launch.
---
--- @param assetIdentifiers table Asset identifiers recorded on photos
--- @return table Result table with status, or errorCode/errorMessage
function M.recognizeLibrary(assetIdentifiers)
    if #assetIdentifiers == 0 then
        return { status = STATUS_SUCCESS }
    end

    local arguments = { 'recognize' }
    for _, assetIdentifier in ipairs(assetIdentifiers) do
        table.insert(arguments, assetIdentifier)
    end
    return runCollectionCommand('library check', arguments)
end

--- Whether a result describes a missing Photos library permission.
--- @param result table A result table from importPhotos or deletePhotos
--- @return boolean
function M.isAuthorizationError(result)
    return result.status == STATUS_ERROR
        and AUTHORIZATION_ERROR_CODES[result.errorCode or ''] == true
end

--- Whether a result describes the user dismissing the confirmation dialog.
--- @param result table A result table from any helper command
--- @return boolean
function M.isUserCancelled(result)
    return result.status == STATUS_ERROR and result.errorCode == USER_CANCELLED
end

--- Whether a result says the album has been deleted in Photos.
--- @param result table A result table from an album command
--- @return boolean
function M.isAlbumMissing(result)
    return result.status == STATUS_ERROR and result.errorCode == ALBUM_NOT_FOUND
end

--- Whether a result says Photos does not look like the library that was published to.
--- @param result table A result table from `recognizeLibrary`
--- @return boolean
function M.isLibraryUnrecognized(result)
    return result.status == STATUS_ERROR and result.errorCode == LIBRARY_NOT_RECOGNIZED
end

--- Whether a photo was kept back for an asset that has since been deleted in Photos.
---
--- The render is skipped for a photo whose asset is already current, so there is no file to
--- import when that asset turns out to be gone. The run cannot recover, but the identifier
--- that led nowhere can be dropped so the next one does.
---
--- @param result table A per-photo result from importPhotos
--- @return boolean
function M.isReuseMissing(result)
    return result.status == STATUS_ERROR and result.errorCode == REUSE_MISSING
end

--- Status value indicating a successful operation
M.STATUS_SUCCESS = STATUS_SUCCESS

--- Status value indicating a failed operation
M.STATUS_ERROR = STATUS_ERROR

return M
