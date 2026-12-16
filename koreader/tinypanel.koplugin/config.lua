--- Lightweight settings wrapper for tinypanel.koplugin.
--- Resolves panel_daemon + INT8 weights from inside tinypanel.koplugin/ml/ first,
--- falling back to <koreader>/panel_ml/.

local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")

local Config = {
    _plugin_dir = nil,
}

function Config.setPluginDir(dir)
    Config._plugin_dir = dir
end

function Config.getPanelMLDir()
    if Config._plugin_dir then
        local bundled = Config._plugin_dir .. "/ml"
        if lfs.attributes(bundled .. "/panel_daemon", "mode") == "file" then
            return bundled
        end
    end
    return DataStorage:getDataDir() .. "/panel_ml"
end

function Config.getPanelMLMode()
    local mode = G_reader_settings and G_reader_settings:readSetting("tinypanel_mode") or "320"
    if mode ~= "320" and mode ~= "416" and mode ~= "cv" then
        return "320"
    end
    return mode
end

function Config.setPanelMLMode(mode)
    if G_reader_settings then
        G_reader_settings:saveSetting("tinypanel_mode", mode)
        G_reader_settings:flush()
    end
end

function Config.getPanelMLInputSize()
    return Config.getPanelMLMode() == "416" and 416 or 320
end

function Config.isPanelDarkMarginsEnabled()
    if not G_reader_settings then return true end
    return G_reader_settings:nilOrTrue("tinypanel_dark_margins")
end

function Config.setPanelDarkMarginsEnabled(val)
    if G_reader_settings then
        G_reader_settings:saveSetting("tinypanel_dark_margins", val == true)
        G_reader_settings:flush()
    end
end

return Config
