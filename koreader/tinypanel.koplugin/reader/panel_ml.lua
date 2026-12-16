--- Local loopback TCP client for the on-device NCNN INT8 YOLO26n manga panel daemon.
---
--- Supports BOTH:
---   * Synchronous `PanelML.detect(doc, pageno, dims)` (on-demand first tap)
---   * Non-blocking async `PanelML.startAsync(doc, pageno, dims, on_done)` so
---     background preloading runs inside the separate C++ daemon process with
---     ZERO UI-thread freeze on KOReader!
---
--- Real Kindle PW4 measurements:
---   * 416px INT8: ~1010 ms/page, 32.0 MB Peak RSS (9.8 MB idle)
---   * 320px INT8:  ~605 ms/page, 21.9 MB Peak RSS (8.7 MB idle)

local Blitbuffer = require("ffi/blitbuffer")
local Config = require("config")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local socket = require("socket")

local PanelML = {
    HOST = "127.0.0.1",
    PORT = 17492,
    TMP_PGM = "/tmp/tinypanel_in.pgm",
    IDLE_SECS = 180,
    _ready = false,
    _inflight = nil, -- { pageno, cli, pgm_path, dims, on_done, poll_action, started_at }
}

local function shellQuote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function getPaths()
    local dir = Config.getPanelMLDir()
    local imgsz = Config.getPanelMLInputSize()
    local bin = dir .. "/panel_daemon"
    local param = dir .. string.format("/yolo26n_%d_int8.ncnn.param", imgsz)
    local weights = dir .. "/yolo26n_416_int8.ncnn.bin"
    if lfs.attributes(param, "mode") ~= "file" then
        imgsz = 416
        param = dir .. "/yolo26n_416_int8.ncnn.param"
    end
    return bin, param, weights, imgsz
end

function PanelML.isAvailable()
    if Config.getPanelMLMode() == "cv" then
        return false
    end
    local bin, param, weights = getPaths()
    return lfs.attributes(bin, "mode") == "file"
        and lfs.attributes(param, "mode") == "file"
        and lfs.attributes(weights, "mode") == "file"
end

local function sendCommand(line, timeout_s)
    local cli = socket.tcp()
    if not cli then
        return nil, "socket create failed"
    end
    cli:settimeout(timeout_s or 8)
    local ok, err = cli:connect(PanelML.HOST, PanelML.PORT)
    if not ok then
        cli:close()
        return nil, err
    end
    local sent, serr = cli:send(line .. "\n")
    if not sent then
        cli:close()
        return nil, serr
    end
    local resp, rerr = cli:receive("*l")
    cli:close()
    if not resp then
        return nil, rerr
    end
    return resp, nil
end

function PanelML.cancelAsync()
    local job = PanelML._inflight
    if not job then return end
    PanelML._inflight = nil
    if job.poll_action then
        UIManager:unschedule(job.poll_action)
    end
    if job.cli then
        pcall(job.cli.close, job.cli)
    end
    if job.pgm_path then
        os.remove(job.pgm_path)
    end
end

function PanelML.stop()
    PanelML.cancelAsync()
    sendCommand("QUIT", 0.5)
    PanelML._ready = false
end

function PanelML.ensureStarted()
    if not PanelML.isAvailable() then
        return false
    end

    if PanelML._ready then
        -- Trust running daemon; callers retry once via ensureStarted(true) if idle-exited
        return true
    end
    local resp = sendCommand("PING", 0.25)
    if resp == "PONG" then
        PanelML._ready = true
        return true
    end

    local bin, param, weights, imgsz = getPaths()
    -- Launch at low CPU priority (nice -n 15) so background async preloading
    -- gets 100% CPU while reading but yields immediately on page/panel swipes!
    -- (Kindle BusyBox has no 'nohup'; '&' matches rakuyomi_client.lua)
    local cmd = string.format(
        "nice -n 15 %s %s %s %d %d %d >/tmp/shreif_panel.log 2>&1 &",
        shellQuote(bin),
        shellQuote(param),
        shellQuote(weights),
        imgsz,
        PanelML.PORT,
        PanelML.IDLE_SECS
    )
    os.execute(cmd)

    for _ = 1, 50 do
        ffiutil.usleep(50000)
        local resp = sendCommand("PING", 0.25)
        if resp == "PONG" then
            PanelML._ready = true
            logger.info("[TinyPanel] PanelML NCNN daemon started (imgsz=" .. tostring(imgsz) .. ")")
            return true
        end
    end

    logger.warn("[TinyPanel] PanelML NCNN daemon failed to start in time")
    return false
end

--- Render page at compact target size (max side = imgsz) directly to P5 grayscale PGM.
local function writePagePGM(document, pageno, dims, max_side, out_path)
    if not document or not document.renderPage or not dims then
        return false
    end
    local zoom = math.min(max_side / math.max(1, dims.w), max_side / math.max(1, dims.h))
    local rect = Geom:new{ x = 0, y = 0, w = dims.w, h = dims.h }
    if document.transformRect then
        rect.scaled_rect = document:transformRect(rect, zoom, 0)
    end

    local tile
    local ok
    if document.configurable and document.configurable.saturation ~= nil then
        ok, tile = pcall(document.renderPage, document, pageno, rect, zoom, 0, 1.0, 1.0, false)
    else
        ok, tile = pcall(document.renderPage, document, pageno, rect, zoom, 0, 1.0, false)
        if not ok or not tile or not tile.bb then
            ok, tile = pcall(document.renderPage, document, pageno, rect, zoom, 0, 1.0, 1.0, false)
        end
    end
    if not ok or not tile or not tile.bb then
        return false
    end

    local bb = tile.bb
    local owned = false
    if bb:getType() ~= Blitbuffer.TYPE_BB8 then
        local g = Blitbuffer.new(bb:getWidth(), bb:getHeight(), Blitbuffer.TYPE_BB8)
        g:blitFrom(bb, 0, 0, 0, 0, bb:getWidth(), bb:getHeight())
        bb = g
        owned = true
    end

    local w, h = bb:getWidth(), bb:getHeight()
    local stride = tonumber(bb.stride)
    local base = ffi.cast("const uint8_t*", bb.data)

    local f = io.open(out_path, "wb")
    if not f then
        if owned then bb:free() end
        return false
    end
    f:write(string.format("P5\n%d %d\n255\n", w, h))
    for y = 0, h - 1 do
        f:write(ffi.string(base + y * stride, w))
    end
    f:close()
    if owned then bb:free() end
    return true
end

local function parsePanelsJson(resp, dims)
    if not resp then return nil end
    local ok, raw = pcall(rapidjson.decode, resp)
    if not ok or type(raw) ~= "table" then
        return nil
    end
    local panels = {}
    local dw, dh = dims.w or 1, dims.h or 1
    for _, b in ipairs(raw) do
        if type(b) == "table" and b.x and b.y and b.w and b.h then
            local p = {
                x = b.x * dw,
                y = b.y * dh,
                w = b.w * dw,
                h = b.h * dh,
            }
            if b.rx and b.ry and b.rw and b.rh then
                p.rx = b.rx * dw
                p.ry = b.ry * dh
                p.rw = b.rw * dw
                p.rh = b.rh * dh
            end
            table.insert(panels, p)
        end
    end
    return panels
end

function PanelML.hasInFlight()
    return PanelML._inflight ~= nil
end

--- If an async preload for `pageno` is already running in panel_daemon, finish
--- reading its socket instead of running a duplicate inference.
function PanelML.awaitInFlight(pageno)
    local job = PanelML._inflight
    if not job or job.pageno ~= pageno then
        return nil
    end
    PanelML._inflight = nil
    if job.poll_action then
        UIManager:unschedule(job.poll_action)
    end
    local resp = nil
    if job.cli then
        job.cli:settimeout(10)
        local line = job.cli:receive("*l")
        if line then
            resp = (job.partial or "") .. line
        end
        pcall(job.cli.close, job.cli)
    end
    if job.pgm_path then
        os.remove(job.pgm_path)
    end
    return parsePanelsJson(resp, job.dims)
end

--- Start a non-blocking background detection request in the separate C++ daemon.
--- Returns true if dispatched, false if busy or unavailable.
function PanelML.startAsync(document, pageno, dims, on_done)
    if PanelML._inflight then
        return false
    end
    if not PanelML.ensureStarted() then
        return false
    end
    local _, _, _, imgsz = getPaths()
    local pgm = string.format("/tmp/shreif_panel_pre_%d.pgm", tonumber(pageno) or 0)
    if not writePagePGM(document, pageno, dims, imgsz, pgm) then
        return false
    end

    local function connectAndSend()
        local c = socket.tcp()
        if not c then return nil end
        c:settimeout(2.0)
        if not c:connect(PanelML.HOST, PanelML.PORT) then
            c:close()
            return nil
        end
        if not c:send("DETECT " .. pgm .. "\n") then
            c:close()
            return nil
        end
        return c
    end

    local cli = connectAndSend()
    if not cli then
        -- Daemon may have idle-exited; restart once and retry
        PanelML._ready = false
        if PanelML.ensureStarted() then
            cli = connectAndSend()
        end
    end
    if not cli then
        os.remove(pgm)
        return false
    end
    -- Switch to non-blocking mode so polling never freezes KOReader's UI!
    cli:settimeout(0)

    local job = {
        pageno = pageno,
        cli = cli,
        pgm_path = pgm,
        dims = dims,
        partial = "",
        started_at = os.time(),
        on_done = on_done,
    }
    PanelML._inflight = job

    local function poll()
        if PanelML._inflight ~= job then return end
        local line, err, partial = job.cli:receive("*l")
        if line then
            PanelML._inflight = nil
            pcall(job.cli.close, job.cli)
            os.remove(job.pgm_path)
            local panels = parsePanelsJson(job.partial .. line, job.dims)
            if job.on_done then
                pcall(job.on_done, panels, job.dims)
            end
            return
        end
        if partial and #partial > 0 then
            job.partial = job.partial .. partial
        end
        if err == "timeout" and (os.time() - job.started_at) < 12 then
            UIManager:scheduleIn(0.12, poll)
            return
        end
        -- Closed / timed out / error
        PanelML._inflight = nil
        pcall(job.cli.close, job.cli)
        os.remove(job.pgm_path)
        if job.on_done then
            pcall(job.on_done, nil, job.dims)
        end
    end

    job.poll_action = poll
    UIManager:scheduleIn(0.15, poll)
    return true
end

--- Run synchronous neural panel detection on `pageno` (reusing any in-flight job first).
function PanelML.detect(document, pageno, dims)
    if PanelML._inflight and PanelML._inflight.pageno == pageno then
        local awaited = PanelML.awaitInFlight(pageno)
        if awaited ~= nil then
            return awaited
        end
    elseif PanelML._inflight then
        -- Wait briefly or cancel unrelated background preload so daemon isn't busy
        PanelML.cancelAsync()
    end

    if not PanelML.ensureStarted() then
        return nil
    end
    local _, _, _, imgsz = getPaths()
    if not writePagePGM(document, pageno, dims, imgsz, PanelML.TMP_PGM) then
        return nil
    end

    local resp, err = sendCommand("DETECT " .. PanelML.TMP_PGM, 10)
    if not resp then
        -- Daemon may have idle-exited after 180s; restart once and retry
        PanelML._ready = false
        if PanelML.ensureStarted() then
            resp, err = sendCommand("DETECT " .. PanelML.TMP_PGM, 10)
        end
    end
    os.remove(PanelML.TMP_PGM)

    if not resp then
        PanelML._ready = false
        logger.warn("[TinyPanel] PanelML detect error:", err)
        return nil
    end

    local panels = parsePanelsJson(resp, dims)
    if not panels then
        logger.warn("[TinyPanel] PanelML invalid JSON:", tostring(resp):sub(1, 80))
        return nil
    end
    return panels
end

return PanelML
