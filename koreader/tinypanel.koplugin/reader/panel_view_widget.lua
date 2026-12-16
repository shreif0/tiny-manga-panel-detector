--- Full-screen, chrome-free Panel View display widget.
---
--- Controls (Manga RTL):
---   * Tap left 38% OR Swipe left->right (east)  = Next panel / next full page
---   * Tap right 38% OR Swipe right->left (west) = Previous panel / prev page
---   * Two-finger Spread / Pinch                 = Zoom in / Zoom out on current panel
---   * Swipe while zoomed in (> 1.0x)            = Pan around zoomed panel (Tap left/right still switches panels)
---   * Double-tap ANYWHERE (or tap top-right pill) = Exit Panel View Mode

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Screen = Device.screen

local PanelViewWidget = InputContainer:extend{
    name = "mangamachine_panel_view",
    disable_double_tap = false,
    image = nil,
    image_disposable = false,
    badge_text = "1/1",
    _refresh_count = 0,
    on_next = nil,
    on_previous = nil,
    on_exit = nil,
    on_zoom = nil,       -- function(factor, screen_pos)
    on_pan = nil,        -- function(direction, distance) -> boolean handled
    is_zoomed = nil,     -- function() -> boolean
    on_toggle_dark = nil,-- function() - long-press top-right badge to toggle dark mode
    on_peek = nil,       -- function() - long-press center to peek full page
    is_peeking = nil,    -- function() -> boolean
    on_peek_exit = nil,  -- function() - tap anywhere during peek to return to panel
}

function PanelViewWidget:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = true

    self:_buildBadge()

    if Device:isTouchDevice() then
        local w, h = self.dimen.w, self.dimen.h
        local full_range = Geom:new{ x = 0, y = 0, w = w, h = h }
        local left_range = Geom:new{ x = 0, y = 0, w = math.floor(w * 0.38), h = h }
        local right_range = Geom:new{ x = math.floor(w * 0.62), y = 0, w = w - math.floor(w * 0.62), h = h }
        local center_range = Geom:new{
            x = math.floor(w * 0.22),
            y = math.floor(h * 0.18),
            w = math.floor(w * 0.56),
            h = math.floor(h * 0.64),
        }

        self.ges_events = {
            -- Badge tap = exit; badge long-press = toggle hardware Dark Mode on the spot
            TapBadge = {
                GestureRange:new{ ges = "tap", range = self._badge_rect },
            },
            HoldBadge = {
                GestureRange:new{ ges = "hold", range = self._badge_rect },
            },
            -- Long-press center = Quick Peek full page (tap anywhere to return)
            HoldCenter = {
                GestureRange:new{ ges = "hold", range = center_range },
            },
            -- Double-tap ANYWHERE exits Panel View Mode immediately
            DoubleTapExit = {
                GestureRange:new{ ges = "double_tap", range = full_range },
            },
            -- Two-finger Spread (zoom in) and Pinch (zoom out)
            SpreadZoom = {
                GestureRange:new{ ges = "spread", range = full_range },
            },
            PinchZoom = {
                GestureRange:new{ ges = "pinch", range = full_range },
            },
            -- Manga RTL: swipe east (left->right) = forward, west = back (or pan while zoomed)
            Swipe = {
                GestureRange:new{ ges = "swipe", range = full_range },
            },
            -- Manga RTL: tap left = forward, tap right = back (or return from Quick Peek)
            TapLeft = {
                GestureRange:new{ ges = "tap", range = left_range },
            },
            TapRight = {
                GestureRange:new{ ges = "tap", range = right_range },
            },
            TapCenter = {
                GestureRange:new{ ges = "tap", range = center_range },
            },
        }
    end

    self:_buildLayout()
end

function PanelViewWidget:_buildBadge()
    self._badge_frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        color = Blitbuffer.COLOR_BLACK,
        bordersize = Size.border.thin,
        radius = Screen:scaleBySize(6),
        padding_left = Screen:scaleBySize(8),
        padding_right = Screen:scaleBySize(8),
        padding_top = Screen:scaleBySize(4),
        padding_bottom = Screen:scaleBySize(4),
        margin = Screen:scaleBySize(10),
        overlap_align = "right",
        TextWidget:new{
            text = self.badge_text or "",
            face = Font:getFace("smallffont", 14),
            bold = true,
        },
    }
    local sz = self._badge_frame:getSize()
    self._badge_rect = Geom:new{
        x = self.dimen.w - sz.w,
        y = 0,
        w = sz.w,
        h = sz.h,
    }
end

function PanelViewWidget:_buildLayout()
    self._image_widget = ImageWidget:new{
        image = self.image,
        image_disposable = false,
        -- MUST be false so hardware Night Mode inverts the manga panel & canvas
        -- into true Dark Mode (white ink on black paper) instead of cancelling it!
        original_in_nightmode = false,
        scale_factor = 1,
    }
    self[1] = OverlapGroup:new{
        allow_mirroring = false,
        dimen = self.dimen,
        self._image_widget,
        self._badge_frame,
    }
end

function PanelViewWidget:setImage(image, image_disposable, badge_text)
    if self._image_widget then
        self._image_widget:free()
    end
    if self.image_disposable and self.image and self.image.free then
        self.image:free()
    end
    self.image = image
    self.image_disposable = image_disposable
    if badge_text ~= nil then
        self.badge_text = badge_text
        self:_buildBadge()
        if self.ges_events and self.ges_events.TapBadge then
            self.ges_events.TapBadge[1].range = self._badge_rect
        end
        if self.ges_events and self.ges_events.HoldBadge then
            self.ges_events.HoldBadge[1].range = self._badge_rect
        end
    end
    self:_buildLayout()
    -- Full e-ink flash every 6 panels keeps high-contrast manga completely ghost-free
    self._refresh_count = (self._refresh_count or 0) + 1
    local refresh_mode = (self._refresh_count % 6 == 0) and "full" or "partial"
    UIManager:setDirty(self, refresh_mode, self.dimen)
end

function PanelViewWidget:onSpreadZoom(_, ges)
    if self.on_zoom then
        local dist = (ges and ges.distance) or 220
        local factor = 1.0 + math.max(0.28, math.min(0.85, dist / 420))
        self.on_zoom(factor, ges and ges.pos)
    end
    return true
end

function PanelViewWidget:onPinchZoom(_, ges)
    if self.on_zoom then
        local dist = (ges and ges.distance) or 220
        local factor = 1.0 + math.max(0.28, math.min(0.85, dist / 420))
        self.on_zoom(1.0 / factor, ges and ges.pos)
    end
    return true
end

function PanelViewWidget:onSwipe(_, ges)
    if self.is_peeking and self.is_peeking() then
        if self.on_peek_exit then self.on_peek_exit() end
        return true
    end
    if self.is_zoomed and self.is_zoomed() and self.on_pan then
        if self.on_pan(ges.direction, ges.distance) then
            return true
        end
    end
    if ges.direction == "east" then
        if self.on_next then self.on_next() end
        return true
    elseif ges.direction == "west" then
        if self.on_previous then self.on_previous() end
        return true
    end
    return true
end

function PanelViewWidget:onHoldCenter()
    if self.on_peek then self.on_peek() end
    return true
end

function PanelViewWidget:onTapCenter()
    if self.is_peeking and self.is_peeking() and self.on_peek_exit then
        self.on_peek_exit()
        return true
    end
    return false
end

function PanelViewWidget:onTapLeft()
    if self.is_peeking and self.is_peeking() then
        if self.on_peek_exit then self.on_peek_exit() end
        return true
    end
    if self.on_next then self.on_next() end
    return true
end

function PanelViewWidget:onTapRight()
    if self.is_peeking and self.is_peeking() then
        if self.on_peek_exit then self.on_peek_exit() end
        return true
    end
    if self.on_previous then self.on_previous() end
    return true
end

function PanelViewWidget:onDoubleTapExit()
    if self.on_exit then self.on_exit() end
    return true
end

function PanelViewWidget:onTapBadge()
    if self.on_exit then self.on_exit() end
    return true
end

function PanelViewWidget:onHoldBadge()
    if self.on_toggle_dark then self.on_toggle_dark() end
    return true
end

function PanelViewWidget:onShow()
    UIManager:setDirty(self, "full", self.dimen)
    return true
end

function PanelViewWidget:onCloseWidget()
    if self._image_widget then
        self._image_widget:free()
        self._image_widget = nil
    end
    if self.image_disposable and self.image and self.image.free then
        self.image:free()
        self.image = nil
    end
    UIManager:setDirty("all", "full")
end

return PanelViewWidget
