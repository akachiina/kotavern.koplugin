-- Theme packages: <data>/theme_packs/<id>/theme.json plus assets/. Data only,
-- never code. A package becomes a chat theme with a "skin": a page background
-- and a frame image around each message (see docs/design-system.md).

local ChatTheme = require("ktui/chat_theme")

local ThemePack = {}

local FITS = { tile = true, center = true, stretch = true }
local EDGES = { tile = true, stretch = true }
local ALIGNS = { left = true, right = true, full = true }
local NAMES = { above = true, hidden = true }

function ThemePack.root()
    return require("kt/files/storage").data_dir() .. "/theme_packs"
end

local function read(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local body = file:read("*a")
    file:close()
    return body
end

local function stamp(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    return ok and lfs.attributes(path, "modification") or 0
end

-- A file of the package, or nil: the path may not leave the folder.
local function asset(dir, path)
    if type(path) ~= "string" or path == "" or path:sub(1, 1) == "/"
        or path:find("..", 1, true) or path:find("\\", 1, true) then
        return nil
    end
    local full = dir .. "/" .. path
    local file = io.open(full, "rb")
    if not file then return nil end
    file:close()
    return full
end

local function number(value, low, high, default)
    local n = tonumber(value)
    if not n then return default end
    return math.floor(math.max(low, math.min(high, n)))
end

local function tbl(value)
    return type(value) == "table" and value or {}
end

local function message(raw, base, dir)
    local merged = {}
    for k, v in pairs(base or {}) do merged[k] = v end
    for k, v in pairs(raw) do merged[k] = v end
    local frame = tbl(merged.frame)
    return {
        align = ALIGNS[merged.align] and merged.align or "full",
        name = NAMES[merged.name] and merged.name or "above",
        frame = {
            image = asset(dir, frame.image),
            slice = number(frame.slice, 0, 256, 0),
            edges = EDGES[frame.edges] and frame.edges or "stretch",
            padding = number(frame.padding, 0, 96, 12),
            fill = ChatTheme.hex_color(frame.fill or "") or "#ffffff",
        },
    }, merged
end

-- raw = decoded theme.json of the package in `dir` -> chat theme, or nil, error.
function ThemePack.parse(raw, dir)
    if type(raw) ~= "table" then return nil, "theme.json is not an object" end
    if raw.schema ~= 1 then return nil, "unsupported theme schema" end
    if raw.mode ~= "chat" then return nil, "only chat packages are supported" end
    local messages = tbl(raw.message)
    local assistant, assistant_raw = message(tbl(messages.assistant), nil, dir)
    local user_raw = tbl(messages.user)
    local user = message(user_raw, user_raw.extends == "assistant" and assistant_raw or nil, dir)
    local background = tbl(raw.background)
    local image = asset(dir, background.image)
    local colors = tbl(raw.colors)
    local theme = ChatTheme.normalize({
        name = raw.name, style = "bubbles", show_avatars = false,
        colors = {
            text = colors.text, surface = colors.surface or "#ffffff",
            italics = colors.italics, quote = colors.quote, border = colors.border,
            ai_panel = assistant.frame.fill, user_panel = user.frame.fill,
        },
    })
    theme.skin = {
        dir = dir,
        stamp = stamp(dir .. "/theme.json"),
        background = image and { image = image, fit = FITS[background.fit] and background.fit or "tile" } or nil,
        assistant = assistant,
        user = user,
    }
    return theme
end

-- { { id = "pack:<folder>", name, theme } }, sorted by folder.
function ThemePack.list()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    local root = ThemePack.root()
    if not ok or lfs.attributes(root, "mode") ~= "directory" then return {} end
    local folders = {}
    for name in lfs.dir(root) do
        if name:sub(1, 1) ~= "." then folders[#folders + 1] = name end
    end
    table.sort(folders)
    local out = {}
    for _i, folder in ipairs(folders) do
        local dir = root .. "/" .. folder
        local body = read(dir .. "/theme.json")
        local decoded
        if body then
            local good, value = pcall(require("kt/core/util").decode_json, body)
            decoded = good and value or nil
        end
        local theme = decoded and ThemePack.parse(decoded, dir)
        if theme then
            out[#out + 1] = { id = "pack:" .. folder,
                name = theme.name ~= "" and theme.name or folder, theme = theme }
        end
    end
    return out
end

-- Install a zip holding theme.json (at the root or in one folder).
function ThemePack.install_zip(zip_path)
    local Extensions = require("kt/platform/extensions")
    local lfs = require("libs/libkoreader-lfs")
    local root = ThemePack.root()
    lfs.mkdir(root)
    local stage = root .. "/.stage"
    Extensions.remove_tree(stage)
    lfs.mkdir(stage)
    local function fail(err)
        Extensions.remove_tree(stage)
        return nil, err
    end
    local ok, err = Extensions.extract_zip(zip_path, stage)
    if not ok then return fail(err) end
    local dir = stage
    if not read(dir .. "/theme.json") then
        for name in lfs.dir(stage) do
            if name:sub(1, 1) ~= "." and read(stage .. "/" .. name .. "/theme.json") then
                dir = stage .. "/" .. name
            end
        end
    end
    local good, raw = pcall(require("kt/core/util").decode_json, read(dir .. "/theme.json") or "")
    local theme, why = ThemePack.parse(good and raw or nil, dir)
    if not theme then return fail(why) end
    local folder = (zip_path:match("([^/]+)%.[zZ][iI][pP]$") or "theme"):lower():gsub("[^%w]+", "-")
    local target = root .. "/" .. folder
    Extensions.remove_tree(target)
    if not os.rename(dir, target) then return fail("cannot install the theme") end
    Extensions.remove_tree(stage)
    return "pack:" .. folder
end

-- === Painting ===============================================================

local cache = {}

-- The image at the screen's scale (decoded once).
local function picture(path)
    local Theme = require("ktui/theme")
    local factor = Theme.scale(100) / 100
    local key = path .. "|" .. factor .. "|" .. stamp(path)
    if cache[key] ~= nil then return cache[key] or nil, factor end
    local ok, image = pcall(function()
        local RenderImage = require("ui/renderimage")
        local source = RenderImage:renderImageFile(path, false)
        if source and factor ~= 1 then
            source = RenderImage:scaleBlitBuffer(source,
                math.max(1, math.floor(source:getWidth() * factor)),
                math.max(1, math.floor(source:getHeight() * factor)), true)
        end
        return source
    end)
    cache[key] = ok and image or false
    return cache[key] or nil, factor
end

local function blit(bb, source, x, y, sx, sy, w, h)
    if w <= 0 or h <= 0 then return end
    bb:alphablitFrom(source, x, y, sx, sy, w, h)
end

local function tile(bb, source, x, y, w, h, sx, sy, sw, sh)
    if sw <= 0 or sh <= 0 then return end
    for dy = 0, h - 1, sh do
        for dx = 0, w - 1, sw do
            blit(bb, source, x + dx, y + dy, sx, sy, math.min(sw, w - dx), math.min(sh, h - dy))
        end
    end
end

local function stretch(bb, source, x, y, w, h, sx, sy, sw, sh)
    if w <= 0 or h <= 0 or sw <= 0 or sh <= 0 then return end
    local Blitbuffer = require("ffi/blitbuffer")
    local part = Blitbuffer.new(sw, sh, source:getType())
    part:blitFrom(source, 0, 0, sx, sy, sw, sh)
    local scaled = part:scale(w, h)
    blit(bb, scaled, x, y, 0, 0, w, h)
    part:free()
    scaled:free()
end

function ThemePack.background(bb, x, y, w, h, skin)
    local spec = skin and skin.background
    if not spec then return end
    local source = picture(spec.image)
    if not source then return end
    local sw, sh = source:getWidth(), source:getHeight()
    if spec.fit == "stretch" then
        stretch(bb, source, x, y, w, h, 0, 0, sw, sh)
    elseif spec.fit == "center" then
        blit(bb, source, x + math.max(0, math.floor((w - sw) / 2)), y + math.max(0, math.floor((h - sh) / 2)),
            math.max(0, math.floor((sw - w) / 2)), math.max(0, math.floor((sh - h) / 2)),
            math.min(w, sw), math.min(h, sh))
    else
        tile(bb, source, x, y, w, h, 0, 0, sw, sh)
    end
end

-- Nine-slice frame around w×h: corners as drawn, edges tiled or stretched.
-- The text area stays flat (frame.fill). False when there is no usable image.
function ThemePack.frame(bb, x, y, w, h, frame)
    if not frame.image then return false end
    local source, factor = picture(frame.image)
    if not source then return false end
    local sw, sh = source:getWidth(), source:getHeight()
    local s = math.floor(frame.slice * factor)
    s = math.max(0, math.min(s, math.floor(math.min(sw, sh, w, h) / 2)))
    local Blitbuffer = require("ffi/blitbuffer")
    local shade = tonumber(frame.fill:sub(2, 3), 16) or 255
    bb:paintRect(x + s, y + s, math.max(0, w - s * 2), math.max(0, h - s * 2), Blitbuffer.Color8(shade))
    if s == 0 then
        stretch(bb, source, x, y, w, h, 0, 0, sw, sh)
        return true
    end
    local edge = frame.edges == "tile" and tile or stretch
    local mw, mh = sw - s * 2, sh - s * 2
    edge(bb, source, x + s, y, w - s * 2, s, s, 0, mw, s)
    edge(bb, source, x + s, y + h - s, w - s * 2, s, s, sh - s, mw, s)
    edge(bb, source, x, y + s, s, h - s * 2, 0, s, s, mh)
    edge(bb, source, x + w - s, y + s, s, h - s * 2, sw - s, s, s, mh)
    blit(bb, source, x, y, 0, 0, s, s)
    blit(bb, source, x + w - s, y, sw - s, 0, s, s)
    blit(bb, source, x, y + h - s, 0, sh - s, s, s)
    blit(bb, source, x + w - s, y + h - s, sw - s, sh - s, s, s)
    return true
end

return ThemePack
