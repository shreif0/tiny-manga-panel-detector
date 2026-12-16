--- Hybrid CV manga panel detector for Kindle PW4.
---
--- Combines two battle-tested computer-vision engines from PanelsPlus:
---   1. Fast ink-map recursive X-Y cut with sheared-gutter support (<= 8 deg),
---      background-invariant (works on both white and black manga gutters),
---      tiny RAM footprint (~40 KB ink map).
---   2. Fallback to KOReader's native k2pdfopt/Leptonica detector (memory-guarded
---      so it never OOMs on PW4) when the page has interlocking/staircase layouts.
---
--- Panels are always returned sorted in manga RTL top-to-bottom reading order.
--- Double-page spreads are processed across the full spread as usual.

local Geometry = require("reader/cv/_geometry")
local NativeDetector = require("reader/cv/_nativedetector")
local PageBitmap = require("reader/cv/_pagebitmap")
local PanelML = require("reader/panel_ml")
local Segmenter = require("reader/cv/_segmenter")
local Settings = require("reader/cv/_settings")
local logger = require("logger")

local PanelDetector = {}

PanelDetector.LOW_CONFIDENCE_AREA_RATIO = 0.88

local MANGA_SETTINGS = {
    mode = "manga",
    detector = "auto",
    panel_grid_cols = 4,
    panel_grid_rows = 7,
    full_page_panel_ratio = 0.90,
    segment_max_panels = 32,
    segment_min_panel_area = 0.008,
    segment_min_panel_side = 0.04,
    segment_single_panel_ratio = 0.60,
    segment_coverage_min = 0.45,
    segment_page_coverage_min = 0.35,
    segment_border_split = false,
}

for k, v in pairs(Settings.defaults) do
    if MANGA_SETTINGS[k] == nil then
        MANGA_SETTINGS[k] = v
    end
end

local function isWholePageSinglePanel(panels, dims)
    if #panels ~= 1 or not dims or (dims.w or 0) <= 0 or (dims.h or 0) <= 0 then
        return false
    end
    local p = panels[1]
    local page_area = dims.w * dims.h
    local panel_area = (p.w or 0) * (p.h or 0)
    return panel_area >= PanelDetector.LOW_CONFIDENCE_AREA_RATIO * page_area
end

--- Detect and sort panels in manga RTL reading order for a page (including spreads).
--- @param ui table KOReader ReaderUI instance.
--- @param pageno number 1-based page number.
--- @param tap_pos? table Optional page-space {page, x, y} hint.
--- @return table[] panels Ordered list of {x, y, w, h}, or empty if full-page/splash.
--- @return table dims Native page dimensions {w, h}.
function PanelDetector.detect(ui, pageno, tap_pos)
    local document = ui and ui.document
    if not document then
        return {}, { w = 1, h = 1 }
    end

    local dims = document:getNativePageDimensions(pageno) or { w = 1, h = 1 }
    local panels = nil
    local engine = "cv"

    -- Pass 0: On-device Neural NCNN INT8 YOLO26n daemon (handles borderless bleeds,
    -- black backgrounds, diagonal cuts, and overlapping speech bubbles cleanly).
    if PanelML.isAvailable() then
        local ok_ml, ml_panels = pcall(PanelML.detect, document, pageno, dims)
        if ok_ml and type(ml_panels) == "table" then
            engine = "ml"
            panels = (#ml_panels > 0) and Geometry.sortReadingOrder(ml_panels, "manga") or {}
        end
    end

    if panels == nil then
        -- Pass 1: Fast ink-map CV segmenter (recursive X-Y cut + sheared gutters)
        local ok_seg, seg_panels = pcall(function()
            local map, reason = PageBitmap.build(document, pageno, MANGA_SETTINGS)
            if not map then
                logger.dbg("[TinyPanel] CV segmenter skipped:", reason)
                return nil
            end
            local found = Segmenter.segment(map, MANGA_SETTINGS)
            local accepted, rejection = Segmenter.accept(found, map, MANGA_SETTINGS)
            if not accepted then
                logger.dbg("[TinyPanel] CV segmenter rejected:", rejection)
                return nil
            end
            return Geometry.sortReadingOrder(found, "manga")
        end)

        if ok_seg and type(seg_panels) == "table" and #seg_panels > 0 then
            panels = seg_panels
        else
            -- Pass 2: Fallback to KOReader's native k2pdfopt/Leptonica detector
            local ok_nat, nat_panels = pcall(function()
                return NativeDetector.collect(ui, MANGA_SETTINGS, pageno, tap_pos)
            end)
            if ok_nat and type(nat_panels) == "table" and #nat_panels > 0 then
                panels = Geometry.sortReadingOrder(nat_panels, "manga")
            end
        end
    end

    panels = panels or {}

    if isWholePageSinglePanel(panels, dims) then
        panels = {}
    end

    logger.info(string.format("[TinyPanel] PanelDetector (%s) page=%d dims=%.0fx%.0f panels=%d",
        engine, pageno, dims.w or 0, dims.h or 0, #panels))
    return panels, dims
end

--- Return 1-based index of panel containing `pos`, or nearest panel center if outside.
function PanelDetector.findTappedPanel(panels, pos)
    if not panels or #panels == 0 then
        return 0
    end
    if not pos then
        return 1
    end
    local best_idx = 1
    local best_dist = math.huge
    for idx, rect in ipairs(panels) do
        if Geometry.rectContains(rect, pos) then
            return idx
        end
        local cx, cy = Geometry.rectCenter(rect)
        local dx = cx - (pos.x or 0)
        local dy = cy - (pos.y or 0)
        local dist = dx * dx + dy * dy
        if dist < best_dist then
            best_dist = dist
            best_idx = idx
        end
    end
    return best_idx
end

return PanelDetector
