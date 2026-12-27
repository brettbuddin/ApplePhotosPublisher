--[[
    Logger

    Shared logger instance for the plugin. All log output goes to:
      ~/Library/Logs/Adobe/Lightroom/LrClassicLogs/ApplePhotosPublisher.log

    A full log is moved aside as the plugin loads, see LogFile.lua.

    Usage:
        local logger = pluginLoad 'lib/Logger'
        logger:info('Message here')
        logger:error('Error details')
        logger:warn('Warning message')

    For detail that is only worth having when looking into a problem, see Trace.lua.
]]

local LrLogger = import 'LrLogger'

local pluginLoad = require 'PluginModuleLoader'
local LogFile = pluginLoad 'lib/LogFile'

LogFile.startAgainWhenFull()

local logger = LrLogger('ApplePhotosPublisher')
LogFile.setLevels(logger)

return logger
