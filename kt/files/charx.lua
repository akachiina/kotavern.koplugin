-- CharX (Character Card V3 in a zip): card.json plus assets. We keep the card
-- and its main portrait, stored as an ordinary PNG (or JSON) character.
-- The companion archive preserves all original assets without extracting them.
local JSON = require("json")
local Png = require("kt/files/png")
local Export = require("kt/files/export")
local Storage = require("kt/files/storage")
local Util = require("kt/core/util")

local CharX = {}

local MAX_CARD = 4 * 1024 * 1024
local MAX_ICON = 20 * 1024 * 1024
local PNG_SIG = "\137PNG\r\n\26\n"

-- Path inside the zip of the icon, preferring the one named "main".
local function icon_path(card)
    local found
    for _i, asset in ipairs(type(card.assets) == "table" and card.assets or {}) do
        if type(asset) == "table" and asset.type == "icon" and type(asset.uri) == "string" then
            -- The specification spells the scheme "embeded".
            local path = asset.uri:match("^embedd?ed://(.+)$")
            if path and (not found or asset.name == "main") then found = path end
        end
    end
    return found
end

-- Other image formats are redrawn as PNG, which is what a card needs.
local function to_png(data, scratch)
    local ok, png = pcall(function()
        local bb = require("ui/renderimage"):renderImageData(data, #data)
        if not bb then return nil end
        local written = bb:writePNG(scratch)
        bb:free()
        if written == false then return nil end
        local f = io.open(scratch, "rb")
        if not f then return nil end
        local content = f:read("*a")
        f:close()
        return content
    end)
    os.remove(scratch)
    if ok and type(png) == "string" and png:sub(1, 8) == PNG_SIG then return png end
end

-- Writes the character into `dir`; `read_asset(path)` returns an entry's bytes.
function CharX.build(card_json, read_asset, dir)
    local ok, data = pcall(Util.decode_json, card_json or "")
    local card = ok and type(data) == "table" and data.data
    if type(card) ~= "table" or type(card.name) ~= "string" or card.name == "" then
        return nil, "no card in the archive"
    end
    local stem = Util.safe_filename(card.name)

    local image
    local wanted = icon_path(card)
    if wanted then
        image = read_asset(wanted)
        if image and image:sub(1, 8) ~= PNG_SIG then
            image = to_png(image, dir .. "/" .. stem .. ".icon.tmp")
        end
    end

    local path = Storage.unique_path(dir, stem, image and "png" or "json")
    -- The JSON as it came, so nothing of the card is lost.
    if not Util.write_file(path, image or card_json) then return nil, "cannot write " .. path end
    if image then
        local source = dir .. "/" .. stem .. ".card.json.tmp"
        local written = Util.write_file(source, card_json)
        local parsed = written and Png.parse_json_card(source, card.name)
        local ok = parsed and Export.rewrite_png_card(path, parsed)
        os.remove(source)
        if not ok then
            os.remove(path)
            return nil, "cannot write the card into the image"
        end
    end
    return path
end

function CharX.import(file_path, dir)
    local ok_arch, Archiver = pcall(require, "ffi/archiver")
    if not ok_arch or not Archiver then return nil, "archive support is unavailable" end
    local archive = Archiver.Reader:new()
    if not archive:open(file_path) then return nil, archive.err or "cannot open the archive" end
    local sizes = {}
    for entry in archive:iterate() do
        if entry.mode == "file" then sizes[entry.path] = entry.size end
    end
    local function read(name, limit)
        local size = tonumber(sizes[name])
        if size and size > 0 and size <= limit then return archive:extractToMemory(name) end
    end
    local path, err = CharX.build(read("card.json", MAX_CARD),
        function(name) return read(name, MAX_ICON) end, dir)
    archive:close()
    if path then
        local kept, copy_err = Export.copy_file(file_path, path .. ".source.charx")
        if not kept then os.remove(path); return nil, copy_err end
    end
    return path, err
end

return CharX
