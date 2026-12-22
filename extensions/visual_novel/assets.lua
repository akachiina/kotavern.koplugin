-- SillyTavern-compatible flat sprite names, not arbitrary paths from a model.
-- Files remain extension-owned. No card data or host files are modified.
local Assets = {}
local defaults = "neutral, admiration, amusement, anger, annoyance, approval, caring, confusion, curiosity, desire, disappointment, disapproval, disgust, embarrassment, excitement, fear, gratitude, grief, joy, love, nervousness, optimism, pride, realization, relief, remorse, sadness, surprise"

local function safe_component(name)
    return type(name) == "string" and #name > 0 and #name <= 120
        and not name:find("[/\\%z]") and not name:find("%.%.")
        and name ~= "." and name:sub(1, 1) ~= "."
end

local function safe_pack(name)
    if type(name) ~= "string" or #name > 240 or name == "" or name:sub(1,1) == "/" or name:sub(-1) == "/" then return false end
    if name:find("//",1,true) then return false end
    for part in name:gmatch("[^/]+") do if not safe_component(part) then return false end end
    return true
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
local function image_ok(path,api)
    if not path then return false end
    if api.has("ui.canvas.image") then
        local info=api.ui.image_info(path)
        if not info then return false end
        local w,h=info.width,info.height
        return info.bytes and info.bytes<=8*1024*1024 and w>0 and h>0 and w<=2048 and h<=2048 and w*h<=3*1024*1024,w,h
    end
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

Assets.valid_pack = safe_pack

function Assets.scan(api, card)
    local name = type(card) == "table" and card.name or ""
    local pack = api.store.chat.get("sprite_folder", name)
    local persona = api.store.chat.get("persona_folder", "")
    local result = { expressions = {}, backgrounds = {}, persona = {}, expression_ids = {}, background_ids = {}, persona_ids = {} }
    local function add(bucket, ids, prefix, names)
        local function put(id,path)
            if bucket[id] or #ids>=64 then return end
            local ok,w,h=image_ok(path,api)
            if ok then bucket[id]={path=path,w=w,h=h};ids[#ids+1]=id end
        end
        if api.has("resources") then
            -- Discover the user's package and managed files in a single
            -- directory. Managed resources win on filename collisions.
            for _,source in ipairs{"data","package"} do
                for _,item in ipairs(api.resources.list(prefix:gsub("/$",""),source) or {}) do
                    local id,ext=item.name:match("^([%w_%-%.]+)%.([%w]+)$")
                    ext=ext and ext:lower()
                    if item.kind=="file" and safe_component(id) and
                        (ext=="png" or ext=="jpg" or ext=="jpeg" or ext=="webp") then put(id,item.path) end
                end
            end
        end
        -- Existing packs/explicit IDs stay usable on older hosts.
        for _,id in ipairs(labels(names)) do
            put(id,api.asset(prefix..id..".png"))
        end
    end
    local names = defaults .. "," .. tostring(api.store.chat.get("expression_names", ""))
    if safe_pack(pack) then
        add(result.expressions, result.expression_ids, "sprites/" .. pack .. "/", names)
    end
    if safe_pack(persona) then
        add(result.persona, result.persona_ids, "sprites/" .. persona .. "/", names)
    end
    add(result.backgrounds, result.background_ids, "backgrounds/",
        api.store.chat.get("background_names", ""))
    local portrait = api.chat.portrait()
    local ok,w,h = image_ok(portrait,api)
    if ok then result.portrait = {path=portrait,w=w,h=h} end
    return result
end

function Assets.resolve(bucket, ids, id, fallback, variant)
    local matches = {}
    if bucket[id] then matches[#matches+1] = bucket[id] end
    if type(id) == "string" then
        for _, name in ipairs(ids) do
            if name ~= id and (name:sub(1,#id+1) == id.."-" or name:sub(1,#id+1) == id..".") then
                matches[#matches+1] = bucket[name]
            end
        end
    end
    if #matches > 0 then return matches[(math.max(1,math.floor(tonumber(variant) or 1))-1)%#matches+1] end
    return bucket[fallback] or bucket.neutral or bucket[ids[1]]
end

function Assets.known(bucket, ids, id)
    if type(id) ~= "string" then return false end
    if bucket[id] then return true end
    for _, name in ipairs(ids) do
        if name:sub(1,#id+1) == id.."-" or name:sub(1,#id+1) == id.."." then return true end
    end
    return false
end

function Assets.available(bucket, ids)
    local result, seen = {}, {}
    for _, id in ipairs(ids) do
        local base = id:match("^(.-)[%-%.]") or id
        for _, name in ipairs({base,id}) do
            if not seen[name] then result[#result+1]=name; seen[name]=true end
        end
    end
    return result
end

return Assets
