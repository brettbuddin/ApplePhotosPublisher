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
        logger:trace('Debug info')  -- Only shown if trace is enabled
]]

local LrLogger = import 'LrLogger'

local pluginLoad = require 'PluginModuleLoader'
local LogFile = pluginLoad 'lib/LogFile'

LogFile.startAgainWhenFull()

local logger = LrLogger('ApplePhotosPublisher')
logger:enable('logfile')

return logger
