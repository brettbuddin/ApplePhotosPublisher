--[[
    Plugin Info Provider

    The plugin's section in the Plug-in Manager: whether the log has extra detail in it.
]]

local LrPrefs = import 'LrPrefs'
local LrView = import 'LrView'

local pluginLoad = require 'PluginModuleLoader'
local LogFile = pluginLoad 'lib/LogFile'

return {
    sectionsForBottomOfDialog = function(f, _)
        return {
            {
                title = 'Troubleshooting',
                bind_to_object = LrPrefs.prefsForPlugin(),
                f:row {
                    f:checkbox {
                        title = 'Put extra detail in the log, to help find a problem',
                        value = LrView.bind(LogFile.PREF_TRACE),
                    },
                },
                f:row {
                    f:static_text {
                        title = 'The log stays on this Mac. It names your albums, photo files and '
                            .. 'Photos identifiers, and holds no pictures. Leave this off unless '
                            .. 'you are looking into a problem, since it makes the log grow '
                            .. 'faster.\n\nTo collect the log in one file on your Desktop, choose '
                            .. 'Library > Plug-in Extras > Save Apple Photos Publisher Diagnostics.',
                        width_in_chars = 60,
                        height_in_lines = 6,
                        fill_horizontal = 1,
                    },
                },
            },
        }
    end,
}
