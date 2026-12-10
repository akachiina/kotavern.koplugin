-- Pictures attached to messages: kept under the data folder, named in the chat
-- file's extra.image, and read only when a request is built.
local Storage = require("kt/files/storage")
local Export = require("kt/files/export")
local Util = require("kt/core/util")

local Images = {}

-- Enough for a model to read a page, small enough for an e-reader's memory.
local MAX_SIDE = 1024
local MIME = { png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg" }

local function dir()
    return Storage.characters_dir():gsub("/characters$", "/images")
end

local function read(path, limit)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read(limit + 1)
    f:close()
    if data and #data <= limit then return data end
end

-- A smaller JPEG of a large or unusual picture; nil when it cannot be redrawn.
local function shrink(data, path)
    local ok, done = pcall(function()
        local RenderImage = require("ui/renderimage")
        local bb = RenderImage:renderImageData(data, #data)
        local w, h = bb:getWidth(), bb:getHeight()
        local scale = MAX_SIDE / math.max(w, h)
        if scale < 1 then
            bb = RenderImage:scaleBlitBuffer(bb, math.floor(w * scale), math.floor(h * scale), true)
        end
        bb:writeToFile(path, "jpg", 85)
        bb:free()
        return true
    end)
    local f = ok and done and io.open(path, "rb")
    if not f then return false end
    local size = f:seek("end")
    f:close()
    return size > 0
end

-- Returns the name to store with the message, or nil for what is not a picture.
function Images.attach(source)
    local ext = tostring(source):lower():match("%.(%w+)$")
    if not (MIME[ext] or ext == "gif" or ext == "webp") then return nil end
    local data = read(source, 20 * 1024 * 1024)
    if not data then return nil end
    require("libs/libkoreader-lfs").mkdir(dir())
    local stem = tostring(os.time()) .. "_" .. tostring(math.random(1000, 9999))
    if shrink(data, dir() .. "/" .. stem .. ".jpg") then return "images/" .. stem .. ".jpg" end
    if not MIME[ext] then return nil end
    local name = stem .. "." .. ext
    if not Util.write_file(dir() .. "/" .. name, data) then return nil end
    return "images/" .. name
end

function Images.load(rel)
    local name = tostring(rel):match("^images/([%w%._%-]+)$")
    local mime = name and MIME[name:match("%.(%w+)$") or ""]
    if not mime or name:find("%.%.") then return nil end
    local data = read(dir() .. "/" .. name, 20 * 1024 * 1024)
    return data and { mime = mime, data = Export.base64(data) } or nil
end

-- Turns each message's picture name into the bytes providers send.
function Images.resolve(messages)
    for _i, message in ipairs(messages) do
        if message.image then
            local loaded = Images.load(message.image)
            message.images = loaded and { loaded } or nil
            message.image = nil
        end
    end
    return messages
end

return Images
