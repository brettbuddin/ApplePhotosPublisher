--[[
    Save Diagnostics

    Writes what the plugin has published, as the catalog has it now, and the plugin's log to
    one text file on the Desktop, to hand to whoever is working out what went wrong. Nothing
    in Photos or in the catalog is changed.
]]

local LrApplication = import 'LrApplication'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrPathUtils = import 'LrPathUtils'
local LrShell = import 'LrShell'
local LrTasks = import 'LrTasks'

local pluginLoad = require 'PluginModuleLoader'
local Diagnostics = pluginLoad 'lib/Diagnostics'
local Trace = pluginLoad 'lib/Trace'
local logger = pluginLoad 'lib/Logger'

LrTasks.startAsyncTask(function()
    LrFunctionContext.callWithContext('saveDiagnostics', function()
        local ok, path = LrTasks.pcall(Diagnostics.writeReport,
            LrApplication.activeCatalog(), LrPathUtils.getStandardFilePath('desktop'))
        if not ok then
            logger:error('Could not save diagnostics: ' .. tostring(path))
            LrDialogs.message('Diagnostics could not be saved', tostring(path), 'critical')
            return
        end

        logger:info('Saved diagnostics to ' .. path)
        local text = 'Saved to your Desktop as ' .. LrPathUtils.leafName(path) .. '.\n\n'
            .. 'It names your collections, albums, photo files and Photos identifiers. It holds '
            .. 'no pictures.'
        if not Trace.enabled() then
            text = text .. '\n\nIf you can make the problem happen again, turn on extra detail '
                .. 'in File > Plug-in Manager, under Troubleshooting, then do that and save again.'
        end
        LrDialogs.message('Diagnostics saved', text, 'info')
        -- Showing the file is a convenience, so failing to is not worth a second dialog.
        LrTasks.pcall(LrShell.revealInShell, path)
    end)
end)
