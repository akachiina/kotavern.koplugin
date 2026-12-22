-- SillyTavern-compatible flat sprite names, not arbitrary paths from a model.
-- Files remain extension-owned. No card data or host files are modified.
local Assets = {}
local defaults = "neutral, admiration, amusement, anger, annoyance, approval, caring, confusion, curiosity, desire, disappointment, disapproval, disgust, embarrassment, excitement, fear, gratitude, grief, joy, love, nervousness, optimism, pride, realization, relief, remorse, sadness, surprise"

local function safe_component(name)
    return type(name) == "string" and #name > 0 and #name <= 120
        and not name:find("[/\\%z]") and not name:find("%.%.")
        and name ~= "." and name:sub(1, 1) ~= "."
end

local function labels(text)
    local ids, seen = {}, {}
    for id in tostring(text or ""):gmatch("[^,;%s]+") do
        if id:match("^[%w_%-%.]+$") and safe_component(id) and not seen[id] then
            seen[id] = true
            ids[#ids + 1] = id
            if #ids == 64 then break end
        end
    end
    return ids
end

-- Bound compressed input and PNG dimensions before passing it to the painter.
-- Supported packs use PNG (including transparent sprites); do not fetch URLs.
local function image_ok(path)
    if not path then return false end
    local f = io.open(path, "rb")
    if not f then return false end
    local head = f:read(24)
    local bytes = f:seek("end")
    f:close()
    if not head or #head < 24 or head:sub(1, 8) ~= "\137PNG\r\n\26\n"
        or head:sub(13, 16) ~= "IHDR" or not bytes or bytes > 8 * 1024 * 1024 then return false end
    local function u32(i)
        local a,b,c,d = head:byte(i,i+3)
        return ((a*256+b)*256+c)*256+d
    end
    local w,h = u32(17),u32(21)
    return w > 0 and h > 0 and w <= 2048 and h <= 2048 and w*h <= 3*1024*1024, w, h
end

function Assets.scan(api, card)
    local name = type(card) == "table" and card.name or ""
    local pack = api.store.chat.get("sprite_folder", name)
    local result = { expressions = {}, backgrounds = {}, expression_ids = {}, background_ids = {} }
    local function add(bucket, ids, prefix, names)
        for _, id in ipairs(labels(names)) do
            local path = api.asset(prefix .. id .. ".png")
            local ok, w, h = image_ok(path)
            if ok then
                bucket[id] = { path = path, w = w, h = h }
                ids[#ids + 1] = id
            end
        end
    end
    if safe_component(pack) then
        add(result.expressions, result.expression_ids, "sprites/" .. pack .. "/",
            defaults .. "," .. tostring(api.store.chat.get("expression_names", "")))
    end
    add(result.backgrounds, result.background_ids, "backgrounds/",
        api.store.chat.get("background_names", ""))
    local portrait = api.chat.portrait()
    local ok,w,h = image_ok(portrait)
    if ok then result.portrait = {path=portrait,w=w,h=h} end
    return result
end
return Assets
