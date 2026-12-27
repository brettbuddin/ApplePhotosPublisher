-- Run from the repository root. No Lightroom or Photos access is required.
--
-- Covers the log: that it cannot grow for good, and that TRACE lines are only in it when asked
-- for.

local ROOT = 'ApplePhotosPublisher.lrplugin/'

-- A folder of our own, laid out as a home folder is.
local base = os.tmpname()
os.remove(base)
local home = base .. '/home'
local logs = home .. '/Library/Logs/Adobe/Lightroom/LrClassicLogs'
assert(os.execute('mkdir -p "' .. logs .. '" "' .. base .. '/desktop"'))

local prefs = {}
local logger = { lines = {}, enabled = 0 }
function logger:enable(actions)
    self.actions = actions
    self.enabled = self.enabled + 1
end
for _, level in ipairs({ 'trace', 'info', 'warn', 'error' }) do
    logger[level] = function(self, line)
        local actions = self.actions
        if actions and actions[level] == 'logfile' then
            table.insert(self.lines, line)
        end
    end
end

local modules = {
    LrLogger = function(name)
        assert(name == 'ApplePhotosPublisher')
        return logger
    end,
    LrPrefs = { prefsForPlugin = function() return prefs end },
    LrTasks = { pcall = pcall },
    LrDate = { currentTime = function() return 0 end },
    LrPathUtils = {
        child = function(parent, child) return parent .. '/' .. child end,
        getStandardFilePath = function(name) return assert(({ home = home })[name], name) end,
    },
    LrFileUtils = {
        delete = os.remove,
        -- As the SDK has it: a file already there is not written over.
        move = function(from, to)
            local file = io.open(to, 'r')
            if file then
                file:close()
                return false
            end
            return os.rename(from, to)
        end,
    },
}
function import(name) return assert(modules[name], name) end
_PLUGIN = { id = 'org.buddin.lrphotossync', path = 'ApplePhotosPublisher.lrplugin' }

local function readFile(path)
    local file = io.open(path, 'r')
    if not file then return nil end
    local content = file:read('*a')
    file:close()
    return content
end
local function writeFile(path, content)
    local file = assert(io.open(path, 'w'))
    file:write(content)
    file:close()
end

--- Load the plugin's modules as Lightroom does when it starts, through the real loader.
local function start()
    package.loaded.PluginModuleLoader = nil
    package.path = ROOT .. '?.lua;' .. package.path
    logger.actions = nil
    return require 'PluginModuleLoader'
end

local pluginLoad = start()
local LogFile = pluginLoad 'lib/LogFile'
assert(LogFile.path() == logs .. '/ApplePhotosPublisher.log')
local limit = LogFile.MAX_BYTES

-- No log yet, and one with room left, are both left alone.
LogFile.startAgainWhenFull()
assert(not readFile(LogFile.path()) and not readFile(LogFile.earlierPath()))
writeFile(LogFile.path(), 'first')
LogFile.startAgainWhenFull()
assert(readFile(LogFile.path()) == 'first')

-- A full one is moved aside when the plugin loads, before it has logged anything.
writeFile(LogFile.path(), string.rep('a', limit + 1))
local move = modules.LrFileUtils.move
modules.LrFileUtils.move = function(...)
    assert(logger.actions == nil, 'the log is not in use yet')
    return move(...)
end
start() 'lib/Logger'
assert(logger.actions, 'and then it is')
assert(not readFile(LogFile.path()) and #readFile(LogFile.earlierPath()) == limit + 1)

-- Only one old one is kept.
writeFile(LogFile.path(), string.rep('b', limit + 1))
logger.actions = nil
LogFile.startAgainWhenFull()
assert(not readFile(LogFile.path()) and readFile(LogFile.earlierPath()):sub(1, 1) == 'b')

-- A log that cannot be moved does not keep the plugin from loading.
writeFile(LogFile.path(), string.rep('c', limit + 1))
modules.LrFileUtils.move = function() error('no') end
start() 'lib/Logger'
assert(logger.actions and #readFile(LogFile.path()) == limit + 1)
print('PASS: a full log is moved aside when the plugin loads, and one old one kept')

-- TRACE is off as the plugin comes, the loader's own lines included, and everything else on.
modules.LrFileUtils.move = move
pluginLoad = start()
local pluginLogger = pluginLoad 'lib/Logger'
local Trace = pluginLoad 'lib/Trace'
local setting = pluginLoad('lib/LogFile').PREF_TRACE
logger.lines, logger.enabled = {}, 0
pluginLoad 'lib/Logger'
Trace.log('unseen', function() error('nothing is asked for while it is off') end)
pluginLogger:trace('unseen')
assert(#logger.lines == 0 and not Trace.enabled())
for _, level in ipairs({ 'info', 'warn', 'error' }) do pluginLogger[level](pluginLogger, level) end
assert(table.concat(logger.lines, ' ') == 'info warn error')
assert(logger.enabled == 0, 'the logger is left alone while the setting stays as it is')

-- Turning it on or off takes effect at once. Only true counts, since a preference can hold
-- anything.
prefs[setting] = 'no'
assert(not Trace.enabled())
prefs[setting] = true
logger.lines = {}
Trace.log('seen', { n = 1 })
assert(logger.lines[1] == 'seen {"n":1}', logger.lines[1])
pluginLogger:info('info')
assert(logger.lines[2] == 'info' and logger.enabled == 1)
prefs[setting] = false
Trace.log('unseen', {})
pluginLogger:trace('unseen')
assert(#logger.lines == 2 and logger.enabled == 2)

-- Preferences that cannot be read leave it off.
modules.LrPrefs.prefsForPlugin = function() error('no preferences') end
assert(not Trace.enabled())
print('PASS: TRACE lines are in the log only when the setting is on')

os.execute('rm -rf "' .. base .. '"')
