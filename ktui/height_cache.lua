-- The height of a chat message depends only on its text, the stylesheet, the
-- font size and the width. Measuring it costs a MuPDF document (about 4 ms on
-- a PC, ten times that on an e-reader), so a long chat took seconds to open
-- every time. The heights are remembered here, in memory and in a small file.
local Util = require("kt/core/util")

local Cache = {}

Cache.LIMIT = 20000
Cache.FLUSH_DELAY = 3

local state = { heights = nil, used = {}, dirty = false, path = nil, css_sig = {} }

local function version()
    local ok, constants = pcall(require, "kt/core/constants")
    return ok and constants.VERSION or "0"
end

-- Two cheap polynomial hashes over the bytes; with the length they make a
-- collision (a wrong height, never a crash) practically impossible.
local function sign(text)
    local h1, h2 = 5381, 7
    local n = #text
    local i = 1
    while i + 3 <= n do
        local a, b, c, d = text:byte(i, i + 3)
        h1 = (h1 * 33 + a) % 4294967296
        h1 = (h1 * 33 + b) % 4294967296
        h1 = (h1 * 33 + c) % 4294967296
        h1 = (h1 * 33 + d) % 4294967296
        h2 = (h2 * 131 + a + b * 3 + c * 7 + d * 11) % 4294967291
        i = i + 4
    end
    while i <= n do
        local a = text:byte(i)
        h1 = (h1 * 33 + a) % 4294967296
        h2 = (h2 * 131 + a) % 4294967291
        i = i + 1
    end
    return ("%x.%x.%d"):format(h1, h2, n)
end

local function default_path()
    local ok, Storage = pcall(require, "kt/files/storage")
    if not ok then return nil end
    return Storage.data_dir() .. "/chat_heights.json"
end

local function load()
    if state.heights then return state.heights end
    state.heights = {}
    state.path = state.path or default_path()
    local f = state.path and io.open(state.path, "rb")
    if not f then return state.heights end
    local text = f:read("*a")
    f:close()
    local ok, data = pcall(Util.decode_json, text)
    if ok and type(data) == "table" and data.version == version() and type(data.heights) == "table" then
        for key, height in pairs(data.heights) do
            if type(key) == "string" and tonumber(height) then state.heights[key] = tonumber(height) end
        end
    end
    return state.heights
end

-- For tests: forget everything and use `path`.
function Cache.reset(path)
    state = { heights = nil, used = {}, dirty = false, path = path, css_sig = {} }
end

function Cache.flush()
    if not state.dirty or not state.heights or not state.path then return end
    local keep, n = {}, 0
    for key, height in pairs(state.heights) do
        if state.used[key] then keep[key], n = height, n + 1 end
    end
    -- What this session did not touch fills the rest of the room.
    for key, height in pairs(state.heights) do
        if n >= Cache.LIMIT then break end
        if not keep[key] then keep[key], n = height, n + 1 end
    end
    if n > Cache.LIMIT then
        local trimmed, count = {}, 0
        for key, height in pairs(keep) do
            if count >= Cache.LIMIT then break end
            trimmed[key], count = height, count + 1
        end
        keep = trimmed
    end
    local ok, encoded = pcall(require("json").encode, { version = version(), heights = keep })
    if ok then Util.write_file(state.path, encoded) end
    state.dirty = false
end

local function schedule_flush()
    if state.scheduled then return end
    local ok, UIManager = pcall(require, "ui/uimanager")
    if not ok or type(UIManager) ~= "table" or not UIManager.scheduleIn then return end
    state.scheduled = true
    UIManager:scheduleIn(Cache.FLUSH_DELAY, function()
        state.scheduled = false
        Cache.flush()
    end)
end

-- The height of `body` under `css`, `base_px` and `width`: remembered, or
-- measured by `measure()` (which returns nil when it cannot).
function Cache.fetch(body, css, base_px, width, measure)
    local heights = load()
    local css_sig = state.css_sig[css]
    if not css_sig then
        css_sig = sign(css)
        state.css_sig[css] = css_sig
    end
    local key = table.concat({ sign(body), css_sig, base_px, width }, "|")
    local height = heights[key]
    if not height then
        height = measure()
        if not height then return nil end
        if Cache.volatile then return height end
        heights[key] = height
        state.dirty = true
        schedule_flush()
    end
    state.used[key] = true
    return height
end

return Cache
