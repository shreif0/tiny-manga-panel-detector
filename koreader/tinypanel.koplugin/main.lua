--- Standalone KOReader plugin for tiny-manga-panel-detector.
--- Double-tap any panel in a .cbz/.cbr manga (or open Tools -> Tiny Manga Panel View)
--- to read panel-by-panel with speech-bubble rescue, X-Y cut reading order,
--- black eye-comfort margins, pinch zoom, and long-press full-page quick peek.

local Blitbuffer = require("ffi/blitbuffer")
local Config = require("config")
local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local PanelML = require("reader/panel_ml")
local PanelView = require("reader/panel_view")
local PanelViewWidget = require("reader/panel_view_widget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local Screen = Device.screen

local TinyPanel = WidgetContainer:extend{
    name = "tinypanel",
    is_doc_only = true,
}

local function isNightMode()
    return G_reader_settings and G_reader_settings:isTrue("night_mode") or false
end

local function toggleNightMode()
    local next_val = not isNightMode()
    G_reader_settings:saveSetting("night_mode", next_val)
    Screen:toggleNightMode()
    UIManager:broadcastEvent(Event:new("ToggleNightMode"))
    UIManager:setDirty("all", "full")
end

function TinyPanel:init()
    if self.path then
        Config.setPluginDir(self.path)
    end
    self.ui.menu:registerToMainMenu(self)
    self.panel_view = PanelView.new(self.ui)
    self._panel_widget = nil
    self._prev_disable_double_tap = nil
end

function TinyPanel:isComicDoc()
    if not self.ui or not self.ui.paging or not self.ui.document then
        return false
    end
    local f = (self.ui.document.file or ""):lower()
    return f:match("%.cbz$") ~= nil or f:match("%.cbr$") ~= nil
end

function TinyPanel:addToMainMenu(menu_items)
    if not self:isComicDoc() then
        return
    end
    menu_items.tinypanel = {
        text = _("Tiny Manga Panel View"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("Enter Panel View"),
                separator = true,
                callback = function()
                    local pageno = self.ui:getCurrentPage()
                    local dims = self.ui.document:getNativePageDimensions(pageno)
                    self:enterPanelViewAt({ page = pageno, x = dims.w / 2, y = dims.h / 2 })
                end,
            },
            {
                text = _("Model: 320px Fast (21.9 MB RAM)"),
                radio = true,
                checked_func = function() return Config.getPanelMLMode() == "320" end,
                callback = function()
                    Config.setPanelMLMode("320")
                    pcall(PanelML.stop)
                end,
            },
            {
                text = _("Model: 416px Best (32.0 MB RAM)"),
                radio = true,
                checked_func = function() return Config.getPanelMLMode() == "416" end,
                callback = function()
                    Config.setPanelMLMode("416")
                    pcall(PanelML.stop)
                end,
            },
            {
                text = _("Fallback: Classic CV (No ML)"),
                radio = true,
                separator = true,
                checked_func = function() return Config.getPanelMLMode() == "cv" end,
                callback = function()
                    Config.setPanelMLMode("cv")
                    pcall(PanelML.stop)
                end,
            },
            {
                text = _("Black eye-comfort margins"),
                checked_func = function() return Config.isPanelDarkMarginsEnabled() end,
                callback = function()
                    Config.setPanelDarkMarginsEnabled(not Config.isPanelDarkMarginsEnabled())
                end,
            },
        },
    }
end

function TinyPanel:onReaderReady()
    if not self:isComicDoc() then
        return
    end
    self.ui.disable_double_tap = false
    if Device.input then
        self._prev_disable_double_tap = Device.input.disable_double_tap
        Device.input.disable_double_tap = false
    end
    self:_setupDoubleTapZone()
    if PanelML.isAvailable() then
        UIManager:scheduleIn(0.6, function()
            pcall(PanelML.ensureStarted)
        end)
    end
end

function TinyPanel:onCloseDocument()
    self:onExitPanelView()
    if self.panel_view then
        self.panel_view:clearCache()
    end
    if Device.input and self._prev_disable_double_tap ~= nil then
        Device.input.disable_double_tap = self._prev_disable_double_tap
        self._prev_disable_double_tap = nil
    end
end

function TinyPanel:_setupDoubleTapZone()
    self.ui:registerTouchZones({
        {
            id = "tinypanel_double_tap",
            ges = "double_tap",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            overrides = {
                "readerconfigmenu_tap",
                "readermenu_tap",
                "tap_forward",
                "tap_backward",
                "readerzooming_double_tap",
            },
            handler = function(ges)
                return self:onDoubleTapPage(ges)
            end,
        },
    })
end

function TinyPanel:onDoubleTapPage(ges)
    if not self.ui or not self.ui.view or not self.ui.document then
        return false
    end
    local pos = self.ui.view:screenToPageTransform(ges.pos)
    if not pos then
        local pageno = self.ui:getCurrentPage()
        local dims = self.ui.document:getNativePageDimensions(pageno)
        pos = {
            page = pageno,
            x = (ges.pos.x / math.max(1, Screen:getWidth())) * dims.w,
            y = (ges.pos.y / math.max(1, Screen:getHeight())) * dims.h,
        }
    end
    self:enterPanelViewAt(pos)
    return true
end

function TinyPanel:enterPanelViewAt(pos)
    if not self.panel_view then
        self.panel_view = PanelView.new(self.ui)
    end
    self.panel_view:enterAt(pos)
    self:_showOrUpdatePanelWidget()
end

function TinyPanel:_renderPanelNative(page, native_rect)
    local doc = self.ui and self.ui.document
    if not doc then return nil end

    local gamma = (doc.configurable and doc.configurable.contrast) or 1.25
    if gamma == 1.0 then
        return doc:drawPagePart(page, native_rect, 0)
    end

    local ok, bb = pcall(function()
        local rect = Geom:new(native_rect)
        local sw, sh = Screen:getWidth(), Screen:getHeight()
        local zoom = math.min(sw / math.max(1, rect.w), sh / math.max(1, rect.h))
        rect.scaled_rect = doc:transformRect(rect, zoom, 0)
        local tile
        if doc.configurable and doc.configurable.saturation ~= nil then
            tile = doc:renderPage(page, rect, zoom, 0, gamma, 1.0, true)
        else
            tile = doc:renderPage(page, rect, zoom, 0, gamma, true)
        end
        return tile and tile.bb or nil
    end)

    if ok and bb then
        return bb
    end
    return doc:drawPagePart(page, native_rect, 0)
end

function TinyPanel:_composeOnCanvas(content_image)
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local img_w, img_h = content_image:getWidth(), content_image:getHeight()
    local doc = self.ui and self.ui.document
    local use_dither = (doc and doc.sw_dithering == true) and not Screen.sw_dithering

    if img_w >= screen_w and img_h >= screen_h and not use_dither then
        return content_image, false
    end

    local want_black = Config.isPanelDarkMarginsEnabled()
    local bg_color = (want_black and not isNightMode())
        and Blitbuffer.COLOR_BLACK
        or Blitbuffer.COLOR_WHITE

    local canvas
    local ok = pcall(function()
        canvas = Blitbuffer.new(screen_w, screen_h, content_image:getType())
        canvas:fill(bg_color)
        local paste_x = math.max(0, math.floor((screen_w - img_w) / 2))
        local paste_y = math.max(0, math.floor((screen_h - img_h) / 2))
        local blit_w = math.min(img_w, screen_w - paste_x)
        local blit_h = math.min(img_h, screen_h - paste_y)
        if blit_w > 0 and blit_h > 0 then
            if use_dither and canvas.ditherblitFrom then
                canvas:ditherblitFrom(content_image, paste_x, paste_y, 0, 0, blit_w, blit_h)
            else
                canvas:blitFrom(content_image, paste_x, paste_y, 0, 0, blit_w, blit_h)
            end
        end
    end)

    if ok and canvas then
        return canvas, true
    end
    if canvas and canvas.free then canvas:free() end
    logger.warn("[TinyPanel] Canvas composition fell back to raw tile")
    return content_image, false
end

function TinyPanel:_prerenderKey(page, rect)
    return string.format(
        "%d:%.1f:%.1f:%.1f:%.1f:%d:%d",
        tonumber(page) or 0,
        rect.x or 0, rect.y or 0, rect.w or 0, rect.h or 0,
        isNightMode() and 1 or 0,
        Config.isPanelDarkMarginsEnabled() and 1 or 0
    )
end

function TinyPanel:_clearPrerender()
    if self._prerender_action then
        UIManager:unschedule(self._prerender_action)
        self._prerender_action = nil
    end
    if self._prerender then
        if self._prerender.owned and self._prerender.image and self._prerender.image.free then
            self._prerender.image:free()
        end
        self._prerender = nil
    end
end

function TinyPanel:_scheduleNextPanelPrerender()
    if self._prerender_action then
        UIManager:unschedule(self._prerender_action)
        self._prerender_action = nil
    end
    if not self.panel_view or not self.panel_view:isActive() or self.panel_view:isZoomed() then
        return
    end
    local action
    action = function()
        if self._prerender_action ~= action then return end
        self._prerender_action = nil
        if not self.panel_view or not self.panel_view:isActive() or self.panel_view:isZoomed() then
            return
        end
        local nxt = self.panel_view:peekNext()
        if not nxt or not nxt.rect then return end
        local key = self:_prerenderKey(nxt.page, nxt.rect)
        if self._prerender and self._prerender.key == key then return end
        local content_image = self:_renderPanelNative(nxt.page, nxt.rect)
        if not content_image then return end
        local image, owned = self:_composeOnCanvas(content_image)
        self:_clearPrerender()
        self._prerender = { key = key, image = image, owned = owned }
    end
    self._prerender_action = action
    UIManager:scheduleIn(0.32, action)
end

function TinyPanel:_showOrUpdatePanelWidget()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local rect = self.panel_view and self.panel_view:currentRect(sw, sh)
    if not rect then return end

    local page = self.panel_view.state.page
    local key = self:_prerenderKey(page, rect)
    local image, owned
    if self._prerender and self._prerender.key == key and self._prerender.image then
        image = self._prerender.image
        owned = self._prerender.owned
        self._prerender = nil
    else
        self:_clearPrerender()
        local content_image = self:_renderPanelNative(page, rect)
        if not content_image then return end
        image, owned = self:_composeOnCanvas(content_image)
    end

    local badge = self.panel_view:statusLabel()
    if self._panel_widget then
        self._panel_widget:setImage(image, owned, badge)
        self:_scheduleNextPanelPrerender()
        return
    end

    self._panel_widget = PanelViewWidget:new{
        image = image,
        image_disposable = owned,
        badge_text = badge,
        on_next = function() self:_onPanelNavigate("next") end,
        on_previous = function() self:_onPanelNavigate("previous") end,
        on_exit = function() self:onExitPanelView() end,
        on_zoom = function(factor, screen_pos)
            if self.panel_view and self.panel_view:zoomBy(factor, screen_pos, Screen:getWidth(), Screen:getHeight()) then
                self:_showOrUpdatePanelWidget()
            end
        end,
        on_pan = function(direction, distance)
            if self.panel_view and self.panel_view:panByDirection(direction, distance, Screen:getWidth(), Screen:getHeight()) then
                self:_showOrUpdatePanelWidget()
                return true
            end
            return false
        end,
        is_zoomed = function()
            return self.panel_view ~= nil and self.panel_view:isZoomed()
        end,
        on_toggle_dark = function()
            toggleNightMode()
            if self._panel_widget and self.panel_view and self.panel_view:isActive() then
                self:_showOrUpdatePanelWidget()
            end
        end,
        on_peek = function()
            if self.panel_view and self.panel_view:setQuickPeek(not self.panel_view:isQuickPeeking()) then
                self:_showOrUpdatePanelWidget()
            end
        end,
        is_peeking = function()
            return self.panel_view ~= nil and self.panel_view:isQuickPeeking()
        end,
        on_peek_exit = function()
            if self.panel_view and self.panel_view:setQuickPeek(false) then
                self:_showOrUpdatePanelWidget()
            end
        end,
    }
    UIManager:show(self._panel_widget, "ui", self._panel_widget.dimen)
    self:_scheduleNextPanelPrerender()
end

function TinyPanel:_onPanelNavigate(direction)
    local result = self.panel_view:navigate(direction)
    if result == "ok" then
        self:_showOrUpdatePanelWidget()
    elseif result == "end_of_book" or result == "beginning_of_book" then
        self:onExitPanelView()
    end
end

function TinyPanel:onExitPanelView()
    self:_clearPrerender()
    if self.panel_view then
        self.panel_view:exit()
    end
    if self._panel_widget then
        UIManager:close(self._panel_widget)
        self._panel_widget = nil
    end
end

return TinyPanel
