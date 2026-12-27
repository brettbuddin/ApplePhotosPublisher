--[[
    Log File

    Where the plugin's log is, and what keeps it from growing for as long as the plugin is
    installed. Lightroom's logger adds to one file and never starts another.
]]

local LrFileUtils = import 'LrFileUtils'
local LrPathUtils = import 'LrPathUtils'

local M = {}

--- How large the log may be when the plugin loads before a new one is started.
M.MAX_BYTES = 4 * 1024 * 1024

--- @param name string A file in Lightroom's log folder
--- @return string Its path
local function inLogFolder(name)
    return LrPathUtils.getStandardFilePath('home')
        .. '/Library/Logs/Adobe/Lightroom/LrClassicLogs/' .. name
end

--- The log Lightroom's logger writes for us.
function M.path()
    return inLogFolder('ApplePhotosPublisher.log')
end

--- The log before it. There is only ever one.
function M.earlierPath()
    return inLogFolder('ApplePhotosPublisher.old.log')
end

--- Move the log aside when it is full, in place of the one before it.
---
--- Called as the plugin loads, which is often enough: Lightroom loads it afresh for every
--- publish and every menu command. Lightroom does not keep the file open between lines, so
--- moving it loses none, even with another publish under way.
---
--- Never raises: a log that cannot be moved is no reason for the plugin not to load.
function M.startAgainWhenFull()
    pcall(function()
        local file = io.open(M.path(), 'r')
        if not file then
            return
        end
        local size = file:seek('end')
        file:close()
        if size > M.MAX_BYTES then
            LrFileUtils.delete(M.earlierPath())
            LrFileUtils.move(M.path(), M.earlierPath())
        end
    end)
end

return M
