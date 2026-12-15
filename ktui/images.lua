-- Shared image cache (chat inline images).
--
-- Design notes:
--   * Downloads are detached curl processes (kt/platform/bgcurl.lua) polled
--     from the UI loop, so the UI never waits on the network. They serve
--     http and https alike (LuaSec is unavailable in KOReader device builds,
--     so socket-based HTTPS silently produced zero images on the Kindle).
--   * Cache file EXTENSION is inferred from magic bytes: the KOReader
--     ImageWidget picks its decoder via DocumentRegistry:isImageFile(),
--     which is extension-based - extensionless files never rendered even
--     with a valid payload (second half of the v2 image fix).
--   * Remote thumbnails can be rate-limited per-minute by their edge, so
--     network fetches go through a small paced queue: max 2 in flight,
--     backoff 1.5/8/30s on the SAME url (edge-cache friendly), and a
--     5-minute cooldown after a final failure.

local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")

local Storage = require("kt/files/storage")

local Images = {}

local MAX_BYTES = 12 * 1024 * 1024
local TIMEOUT = 20

-- Pacing (remote edge budgets): at most 2 simultaneous fetches, retries at
-- the site's own intervals, and only one fetch per URL per 5-minute window.
local MAX_INFLIGHT = 2
local BACKOFF_STEPS = { 1.5, 8, 30 }
local COOLDOWN = 300
local USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36"

local queue = {
    count = 0,          -- in-flight fetches
    pending = {},       -- url -> { task, ... } waiting for a slot
    order = {},         -- FIFO order of pending urls
    inflight = {},      -- url -> task
    attempts = {},      -- url -> next backoff index
    last_fail = {},     -- url -> os.time() of final failure
    handles = {},       -- url -> BgCurl handle (abortable)
}

-- 64-bit-ish URL hash (two 32-bit djb2 lanes, different seeds).
function Images.hash(url)
    url = tostring(url or "")
    local h1 = 5381
    local h2 = 52711
    for i = 1, #url do
        local b = url:byte(i)
        h1 = (h1 * 33 + b) % 4294967296
        h2 = (h2 * 31 + b + i) % 4294967296
    end
    return string.format("%08x%08x", h1, h2)
end

-- sniff_ext returns "png", "webp", "gif", "jpg" or nil from magic bytes.
local function sniff_ext(bytes)
    if not bytes or #bytes < 12 then return nil end
    if bytes:sub(1, 8) == "\137PNG\r\n\026\n" then return "png" end
    if bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then return "webp" end
    if bytes:sub(1, 3) == "\255\216\255" then return "jpg" end
    if bytes:sub(1, 6) == "GIF89a" or bytes:sub(1, 6) == "GIF87a" then return "gif" end
    return nil
end

local function cache_dir()
    return Storage.chat_images_dir()
end

-- path_for resolves the cached file for url WITHOUT knowing the extension:
-- any img_<hash>.* present wins. The extension is appended on first save.
function Images.path_for(url)
    local base = cache_dir() .. "/img_" .. Images.hash(url)
    return base
end

-- Cheap, repaint-safe lookup.
function Images.cached_path(url)
    if not url or url == "" or not lfs_ok then
        return nil
    end
    local base = Images.path_for(url)
    for _, ext in ipairs({ "webp", "png", "jpg", "gif" }) do
        local p = base .. "." .. ext
        local attr = lfs.attributes(p, "mode")
        if attr == "file" and (lfs.attributes(p, "size") or 0) > 0 then
            return p
        end
    end
    -- Legacy cache (extensionless, pre-v2) still renders for PNG.
    local attr = lfs.attributes(base, "mode")
    if attr == "file" and (lfs.attributes(base, "size") or 0) > 0 then
        return base
    end
    return nil
end

-- Move a finished download into the cache (extension from the magic bytes).
-- Renaming keeps megabytes out of Lua strings; across filesystems it falls
-- back to a chunked copy. Returns the cache path or nil + error.
local function install_cache(url, body_file)
    local dir = cache_dir()
    if lfs_ok and lfs.attributes(dir, "mode") ~= "directory" then
        pcall(function() lfs.mkdir(dir) end)
    end
    local source = io.open(body_file, "rb")
    if not source then return nil, "cannot read download" end
    local ext = sniff_ext(source:read(12))
    source:close()
    if not ext then return nil, "not an image" end
    local path = Images.path_for(url) .. "." .. ext
    if os.rename(body_file, path) then return path end
    source = io.open(body_file, "rb")
    local target = source and io.open(path, "wb")
    if not target then
        if source then source:close() end
        return nil, "cannot write cache"
    end
    for chunk in function() return source:read(65536) end do target:write(chunk) end
    source:close()
    target:close()
    return path
end

-- Queue epoch: abort_all() bumps it so timers scheduled before it (backoff,
-- repaint) do nothing after the app closed.
local epoch = 0

-- Settle one url after an attempt: retry with backoff, or finish and repaint.
local pump
local function settle(url, task, path, err)
    queue.count = queue.count - 1
    queue.inflight[url] = nil
    queue.handles[url] = nil
    local UIManager = require("ui/uimanager")
    local mine = epoch
    if not path then
        -- Backoff on the SAME url (edge cache friendly).
        local step = queue.attempts[url] or 1
        queue.attempts[url] = step + 1
        if step <= #BACKOFF_STEPS then
            UIManager:scheduleIn(BACKOFF_STEPS[step], function()
                if mine ~= epoch then return end
                table.insert(queue.order, url)
                queue.pending[url] = task
                pump()
            end)
            pump()
            return
        end
        queue.last_fail[url] = os.time()
    end
    queue.attempts[url] = nil
    if task.on_done then pcall(task.on_done, path, err) end
    -- One repaint after the attempt settles (success or failure), scoped to
    -- the content area under the header (a full-dim repaint per image would
    -- re-waveform the whole screen).
    UIManager:scheduleIn(0.05, function()
        if mine ~= epoch then return end
        local app = task.app
        local view = app and app.view
        -- The user may have left the page that asked for the image (another
        -- chat, a menu, the book reader): the file is cached for next time,
        -- but nothing needs repainting now.
        if app and app.state and app.state.page ~= task.page then return end
        if view and view.refresh then
            local region = view.content_region
            pcall(function() if region then view:refresh(nil, region) else view:refresh() end end)
        end
    end)
    pump()
end

-- Queue drain: start pending downloads while slots are free. Each one is a
-- detached curl (BgCurl): the UI thread never waits on the network.
pump = function()
    while queue.count < MAX_INFLIGHT and #queue.order > 0 do
        local url = table.remove(queue.order, 1)
        local task = queue.pending[url]
        queue.pending[url] = nil
        if task then
            queue.count = queue.count + 1
            queue.inflight[url] = task
            local handle, spawn_err = require("kt/platform/bgcurl").get(url, {
                max_time = TIMEOUT, max_bytes = MAX_BYTES, user_agent = USER_AGENT,
                on_done = function(body_file, _code, err)
                    local path, install_err
                    if body_file then path, install_err = install_cache(url, body_file) end
                    settle(url, task, path, install_err or err)
                end,
            })
            if handle then
                queue.handles[url] = handle
            else
                settle(url, task, nil, spawn_err)
            end
        end
    end
end

-- Stop everything in flight (the app is closing): kill the curls, drop the
-- waiting urls and invalidate pending timers. Cached files stay.
function Images.abort_all()
    epoch = epoch + 1
    for _url, handle in pairs(queue.handles) do pcall(handle.abort) end
    queue.count, queue.pending, queue.order = 0, {}, {}
    queue.inflight, queue.handles, queue.attempts = {}, {}, {}
end

-- Repaint-safe enqueue: returns the cached path when present; otherwise
-- schedules the download through the paced queue. Replaces the old
-- ensure() contract (same signature, same repaint behaviour).
function Images.ensure(url, app)
    local cached = Images.cached_path(url)
    if cached then
        return cached
    end
    if not app or not url or url == "" then
        return nil
    end
    local now = os.time()
    if queue.inflight[url] or queue.pending[url] then
        return nil
    end
    if queue.last_fail[url] and now - queue.last_fail[url] < COOLDOWN then
        return nil
    end
    queue.pending[url] = { app = app, page = app.state and app.state.page }
    table.insert(queue.order, url)
    pump()
    return nil
end

-- Test hook: number of urls waiting for a slot (harness).
function Images.pending_count()
    return #queue.order
end

-- Test hook: true while any fetch is queued or in flight (harness).
function Images._queue_busy()
    return queue.count > 0 or #queue.order > 0 or next(queue.inflight) ~= nil
end

-- Test hook: remove every cache variant of url (harness; the on-disk cache
-- persists between runs, so tests must scrub all extensions).
function Images._purge(url)
    local base = Images.path_for(url)
    os.remove(base)
    for _, ext in ipairs({ "webp", "png", "jpg", "gif", "bin" }) do
        os.remove(base .. "." .. ext)
    end
end

-- Test hook: wipe the pacing state (harness).
function Images._reset_queue()
    queue.handles = {}
    queue.count = 0
    queue.pending = {}
    queue.order = {}
    queue.inflight = {}
    queue.attempts = {}
    queue.last_fail = {}
end

return Images
