--- Exact Panel View state machine per user spec + zero-stall async preloading
--- and persistent per-chapter disk caching.
---
--- 1. Page opens in normal full-page view (including double-page spreads).
--- 2. User double-taps a panel -> enters Panel View Mode zoomed directly into
---    the tapped panel (RTL top-to-bottom order).
--- 3. Scrolling forward (tap left / swipe left->right):
---      - If on full-page checkpoint (index == 0):
---          * If page has panels: zooms into panel 1 (index = 1).
---          * If page has 0 panels (splash/cover): goes to next page's full view.
---      - If on panel i < #panels: advances to panel i + 1.
---      - If on last panel (i == #panels): IMMEDIATELY displays next page in
---        FULL VIEW (index = 0) while STAYING in Panel View Mode (zero ML wait
---        and zero redundant hidden ReaderUI render!).
---      - Scrolling forward again from that full view zooms into panel 1 of
---        that new page.
---      - Scrolling forward past the last panel of the last page signals
---        "end_of_book" so the reader can advance to the next chapter.
--- 4. Scrolling backward (tap right / swipe right->left):
---      - If on panel i > 1: panel i - 1.
---      - If on panel 1: current page's full view (index = 0).
---      - If on full view (index == 0): previous page's last panel (or full
---        view if 0 panels), or "beginning_of_book" on page 1.
--- 5. Double-tap ANYWHERE at any time -> exits Panel View Mode back to regular
---    page-by-page reading on the current page.

local Config = require("config")
local DocSettings = require("docsettings")
local Event = require("ui/event")
local Geometry = require("reader/cv/_geometry")
local PanelDetector = require("reader/panel_detector")
local PanelML = require("reader/panel_ml")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")

local PanelView = {}
PanelView.__index = PanelView

PanelView.PRELOAD_PAGES_AHEAD = 3
PanelView.MAX_CACHE_ENTRIES = 80
PanelView.MIN_ZOOM = 1.0
PanelView.MAX_ZOOM = 4.5

function PanelView.new(ui)
    return setmetatable({
        ui = ui,
        state = nil,
        panel_cache = {},
        cache_order = {},
        preload_action = nil,
        _disk_loaded_for = nil,
        _disk_dirty = false,
        zoom = 1.0,
        zoom_cx = nil,
        zoom_cy = nil,
        quick_peek = false,
    }, PanelView)
end

-- Persistent per-chapter JSON cache (<cbz>.sdr/panels_v2_<mode>.json) ---------

function PanelView:_diskCachePath()
    local file = self.ui and self.ui.document and self.ui.document.file
    if not file or file == "" then return nil end
    local ok, sdr = pcall(DocSettings.getSidecarDir, DocSettings, file)
    if not ok or not sdr or sdr == "" then return nil end
    local mode = Config.getPanelMLMode()
    return sdr .. "/panels_v2_" .. tostring(mode) .. ".json", sdr
end

function PanelView:_ensureDiskCacheLoaded()
    local path = self:_diskCachePath()
    if not path or self._disk_loaded_for == path then return end
    self._disk_loaded_for = path
    self._disk_dirty = false
    local f = io.open(path, "rb")
    if not f then return end
    local raw = f:read("*a")
    f:close()
    local ok, data = pcall(rapidjson.decode, raw)
    if ok and type(data) == "table" then
        for k, entry in pairs(data) do
            local pno = tonumber(k)
            if pno and type(entry) == "table" and entry.dims and type(entry.panels) == "table" then
                if #entry.panels > 1 then
                    Geometry.sortReadingOrder(entry.panels, "manga")
                end
                self.panel_cache[pno] = { dims = entry.dims, panels = entry.panels }
                table.insert(self.cache_order, pno)
            end
        end
    end
end

function PanelView:_saveDiskCache()
    if not self._disk_dirty then return end
    local path, sdr = self:_diskCachePath()
    if not path then return end
    if sdr and lfs.attributes(sdr, "mode") ~= "directory" then
        lfs.mkdir(sdr)
    end
    local out = {}
    for pno, entry in pairs(self.panel_cache) do
        out[tostring(pno)] = { dims = entry.dims, panels = entry.panels }
    end
    local f = io.open(path, "wb")
    if f then
        f:write(rapidjson.encode(out))
        f:close()
        self._disk_dirty = false
    end
end

function PanelView:_storeCached(pageno, dims, panels)
    local had = self.panel_cache[pageno] ~= nil
    self.panel_cache[pageno] = { dims = dims, panels = panels }
    self._disk_dirty = true
    if not had then
        table.insert(self.cache_order, pageno)
        while #self.cache_order > PanelView.MAX_CACHE_ENTRIES do
            local old_page = table.remove(self.cache_order, 1)
            if not self.state or self.state.page ~= old_page then
                self.panel_cache[old_page] = nil
            end
        end
    end
end

function PanelView:resetZoom()
    self.zoom = 1.0
    self.zoom_cx = nil
    self.zoom_cy = nil
    self.quick_peek = false
end

function PanelView:isQuickPeeking()
    return self.quick_peek == true
end

function PanelView:setQuickPeek(enabled)
    if not self.state then return false end
    local next_val = (enabled == true) and (self.state.index ~= 0)
    if self.quick_peek == next_val then return false end
    self.quick_peek = next_val
    return true
end

function PanelView:isZoomed()
    return (self.zoom or 1.0) > 1.02
end

function PanelView:isActive()
    return self.state ~= nil
end

function PanelView:clearCache()
    self:_saveDiskCache()
    self:cancelPreload()
    self.panel_cache = {}
    self.cache_order = {}
    self._disk_loaded_for = nil
    self._disk_dirty = false
end

function PanelView:getOrDetect(pageno, tap_pos)
    self:_ensureDiskCacheLoaded()
    local cached = self.panel_cache[pageno]
    if cached then
        return cached.dims, cached.panels
    end
    local panels, dims = PanelDetector.detect(self.ui, pageno, tap_pos)
    self:_storeCached(pageno, dims, panels)
    return dims, panels
end

function PanelView:cancelPreload()
    if self.preload_action then
        UIManager:unschedule(self.preload_action)
        self.preload_action = nil
    end
    PanelML.cancelAsync()
end

local function postProcessMLPanels(panels, dims)
    if not panels or #panels == 0 then return {} end
    local sorted = Geometry.sortReadingOrder(panels, "manga")
    if #sorted == 1 and dims and (dims.w or 0) > 0 and (dims.h or 0) > 0 then
        local p = sorted[1]
        if ((p.w or 0) * (p.h or 0)) >= PanelDetector.LOW_CONFIDENCE_AREA_RATIO * (dims.w * dims.h) then
            return {}
        end
    end
    return sorted
end

--- Non-blocking multi-page-ahead background preloader.
--- When NCNN ML is active, dispatches inference asynchronously to the separate
--- C++ daemon process so KOReader's UI never stalls while reading!
function PanelView:schedulePreload(from_page, delay)
    if self.preload_action then
        UIManager:unschedule(self.preload_action)
        self.preload_action = nil
    end
    local action
    action = function()
        if self.preload_action ~= action then return end
        self.preload_action = nil
        if not self.state or not self.ui or not self.ui.document then return end
        self:_ensureDiskCacheLoaded()

        -- Find the next uncached page within [from_page .. from_page + PRELOAD_PAGES_AHEAD]
        local doc = self.ui.document
        local target = nil
        local p = from_page
        for step = 0, PanelView.PRELOAD_PAGES_AHEAD do
            if step > 0 then
                p = doc:getNextPage(p)
            end
            if not p or p == 0 then break end
            if not self.panel_cache[p] then
                target = p
                break
            end
        end

        if not target then
            self:_saveDiskCache()
            return
        end

        if PanelML.isAvailable() then
            if PanelML.hasInFlight() then
                -- Another async job is already crunching; check again shortly
                self.preload_action = action
                UIManager:scheduleIn(0.35, action)
                return
            end
            local dims = doc:getNativePageDimensions(target) or { w = 1, h = 1 }
            local dispatched = PanelML.startAsync(doc, target, dims, function(raw_panels, d)
                if not self.state then return end
                if type(raw_panels) == "table" then
                    local panels = postProcessMLPanels(raw_panels, d)
                    self:_storeCached(target, d, panels)
                    logger.info(string.format("[TinyPanel] Preloaded (ml) page=%d panels=%d", target, #panels))
                    -- If user is currently waiting on full-page checkpoint of `target`, attach panels silently
                    if self.state and self.state.page == target and self.state.panels == nil then
                        self.state.panels = panels
                    end
                    -- Chain-preload the next uncached page!
                    self:schedulePreload(self.state.page, 0.35)
                end
            end)
            if dispatched then return end
        end

        -- Classic CV fallback preload (fast ~350ms on PW4)
        self:getOrDetect(target, nil)
    end
    self.preload_action = action
    UIManager:scheduleIn(delay or 0.25, action)
end

--- Enter Panel View Mode at `pos` ({page, x, y}) from a double-tap.
function PanelView:enterAt(pos)
    local pageno = pos.page
    local dims, panels = self:getOrDetect(pageno, pos)
    local idx = 0
    if #panels > 0 then
        idx = PanelDetector.findTappedPanel(panels, pos)
    end
    self:resetZoom()
    self.state = {
        page = pageno,
        dims = dims,
        panels = panels,
        index = idx,
    }
    logger.info(string.format("[TinyPanel] PanelView enter page=%d panel=%d/%d", pageno, idx, #panels))
    self:schedulePreload(pageno)
    return true
end

function PanelView:baseRect()
    local s = self.state
    if not s then return nil end
    if s.index == 0 or not s.panels or not s.panels[s.index] then
        return { x = 0, y = 0, w = s.dims.w, h = s.dims.h }
    end
    return s.panels[s.index]
end

function PanelView:currentRect(screen_w, screen_h)
    local s = self.state
    if not s then return nil end
    if self.quick_peek then
        return { x = 0, y = 0, w = s.dims.w, h = s.dims.h }
    end
    local base = self:baseRect()
    if not base then return nil end
    local z = self.zoom or 1.0
    if z <= 1.02 then
        return base
    end

    -- Grow the zoomed panel to fill the full screen aspect ratio instead of staying
    -- trapped inside the original panel's aspect box! As zoom increases, wide panels
    -- expand vertically and tall panels expand horizontally into the black margins.
    -- Also allow gentle 12% pan-slack past `base` (clamped to page bounds) so the
    -- user can slide over to inspect any extreme edge spillover without exiting!
    local sw = math.max(1, screen_w or self._last_sw or 1072)
    local sh = math.max(1, screen_h or self._last_sh or 1448)
    self._last_sw, self._last_sh = sw, sh

    local bw = math.max(1, base.w or 1)
    local bh = math.max(1, base.h or 1)
    local base_scale = math.min(sw / bw, sh / bh)
    local target_scale = base_scale * z

    local zw = math.max(24, math.min(bw, sw / target_scale))
    local zh = math.max(24, math.min(bh, sh / target_scale))

    local page_w = (s.dims and s.dims.w) or (base.x + bw)
    local page_h = (s.dims and s.dims.h) or (base.y + bh)
    local slack_x = page_w * 0.12
    local slack_y = page_h * 0.12

    local min_x = math.max(0, (base.x or 0) - slack_x)
    local max_x = math.min(page_w, (base.x or 0) + bw + slack_x) - zw
    local min_y = math.max(0, (base.y or 0) - slack_y)
    local max_y = math.min(page_h, (base.y or 0) + bh + slack_y) - zh
    if max_x < min_x then max_x = min_x end
    if max_y < min_y then max_y = min_y end

    local cx = self.zoom_cx or ((base.x or 0) + bw / 2)
    local cy = self.zoom_cy or ((base.y or 0) + bh / 2)

    local x = math.max(min_x, math.min(max_x, cx - zw / 2))
    local y = math.max(min_y, math.min(max_y, cy - zh / 2))
    self.zoom_cx = x + zw / 2
    self.zoom_cy = y + zh / 2

    return { x = x, y = y, w = zw, h = zh }
end

--- Peek the next forward panel/page rect without mutating state (for idle 1-panel
--- bitmap pre-rendering so panel-to-panel taps feel instant!).
function PanelView:peekNext()
    local s = self.state
    if not s or not self.ui or not self.ui.document then return nil end

    if s.index == 0 then
        if s.panels and #s.panels > 0 then
            return { page = s.page, rect = s.panels[1] }
        end
        return nil
    end

    if s.panels and s.index < #s.panels then
        return { page = s.page, rect = s.panels[s.index + 1] }
    end

    local next_page = self.ui.document:getNextPage(s.page)
    if not next_page or next_page == 0 or next_page == s.page then
        return nil
    end
    local cached = self.panel_cache[next_page]
    local dims = (cached and cached.dims) or self.ui.document:getNativePageDimensions(next_page)
    if not dims or (dims.w or 0) <= 0 or (dims.h or 0) <= 0 then
        return nil
    end
    return {
        page = next_page,
        rect = { x = 0, y = 0, w = dims.w, h = dims.h },
    }
end

function PanelView:zoomBy(factor, screen_pos, screen_w, screen_h)
    local cur = self:currentRect(screen_w, screen_h)
    if not cur then return false end

    local old_z = self.zoom or 1.0
    local new_z = old_z * (factor or 1.0)
    if new_z < 1.08 then
        if old_z <= 1.02 then
            return false
        end
        self:resetZoom()
        return true
    end
    if new_z > PanelView.MAX_ZOOM then
        new_z = PanelView.MAX_ZOOM
    end
    if math.abs(new_z - old_z) < 0.02 then
        return false
    end

    if screen_pos and screen_w and screen_h and screen_w > 0 and screen_h > 0 then
        local fx = math.max(0, math.min(1, (screen_pos.x or screen_w / 2) / screen_w))
        local fy = math.max(0, math.min(1, (screen_pos.y or screen_h / 2) / screen_h))
        local focus_x = cur.x + fx * cur.w
        local focus_y = cur.y + fy * cur.h
        local cur_cx = cur.x + cur.w / 2
        local cur_cy = cur.y + cur.h / 2
        self.zoom_cx = cur_cx + (focus_x - cur_cx) * 0.55
        self.zoom_cy = cur_cy + (focus_y - cur_cy) * 0.55
    elseif not self.zoom_cx then
        self.zoom_cx = cur.x + cur.w / 2
        self.zoom_cy = cur.y + cur.h / 2
    end

    self.zoom = new_z
    self:currentRect(screen_w, screen_h)
    return true
end

function PanelView:panByDirection(direction, distance, screen_w, screen_h)
    if not self:isZoomed() then return false end
    local cur = self:currentRect(screen_w, screen_h)
    if not cur then return false end

    local frac = math.max(0.25, math.min(0.75, (distance or 300) / math.max(1, math.min(screen_w or 1072, screen_h or 1448))))
    local dx, dy = 0, 0
    if direction == "east" then
        dx = -cur.w * frac
    elseif direction == "west" then
        dx = cur.w * frac
    elseif direction == "south" then
        dy = -cur.h * frac
    elseif direction == "north" then
        dy = cur.h * frac
    else
        return false
    end

    self.zoom_cx = (self.zoom_cx or (cur.x + cur.w / 2)) + dx
    self.zoom_cy = (self.zoom_cy or (cur.y + cur.h / 2)) + dy
    self:currentRect(screen_w, screen_h)
    return true
end

function PanelView:statusLabel()
    local s = self.state
    if not s then return "" end
    if self.quick_peek then
        return "Peek · Tap to return"
    end
    local base_lbl
    if s.index == 0 then
        base_lbl = (s.panels == nil or #s.panels > 0) and "Full" or "Page"
    else
        base_lbl = string.format("%d/%d", s.index, #(s.panels or {}))
    end
    if self:isZoomed() then
        return string.format("%s · %.1fx", base_lbl, self.zoom)
    end
    return base_lbl
end

--- Navigate "next" or "previous".
--- Returns: "ok" | "end_of_book" | "beginning_of_book" | "inactive"
function PanelView:navigate(direction)
    local s = self.state
    if not s then
        return "inactive"
    end
    self:resetZoom()

    if direction == "next" then
        -- If we landed lazily on Full-Page Checkpoint (s.panels == nil), resolve panels now
        -- (typically already finished in cache or nearly done via async preload!)
        if s.index == 0 and s.panels == nil then
            local dims, panels = self:getOrDetect(s.page, nil)
            s.dims = dims
            s.panels = panels
        end

        if s.panels and s.index < #s.panels then
            s.index = s.index + 1
            return "ok"
        end

        local next_page = self.ui.document:getNextPage(s.page)
        if not next_page or next_page == 0 or next_page == s.page then
            return "end_of_book"
        end

        -- ZERO-STALL PAGE FLIP:
        -- 1. Do NOT call hidden ReaderUI GotoPage (avoids double full-page rendering!).
        -- 2. Do NOT block waiting for panel detection before showing Full Page (index = 0)!
        self:_ensureDiskCacheLoaded()
        local cached = self.panel_cache[next_page]
        local dims = (cached and cached.dims) or self.ui.document:getNativePageDimensions(next_page) or { w = 1, h = 1 }
        self.state = {
            page = next_page,
            dims = dims,
            panels = cached and cached.panels or nil, -- nil = async preload fills it in!
            index = 0,
        }
        self:schedulePreload(next_page)
        return "ok"
    else
        if s.index > 0 then
            s.index = s.index - 1
            return "ok"
        end

        local prev_page = self.ui.document:getPrevPage(s.page)
        if not prev_page or prev_page == 0 or prev_page == s.page then
            return "beginning_of_book"
        end

        local dims, panels = self:getOrDetect(prev_page, nil)
        self.state = {
            page = prev_page,
            dims = dims,
            panels = panels,
            index = #panels,
        }
        return "ok"
    end
end

function PanelView:exit()
    if not self.state then
        return
    end
    self:_saveDiskCache()
    self:cancelPreload()
    self:resetZoom()
    local page = self.state.page
    self.state = nil
    if self.ui and self.ui.document then
        self.ui:handleEvent(Event:new("GotoPage", page))
    end
end

return PanelView
