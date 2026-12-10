local Util = {}

function Util.fixUtf8(str, replacement)
    if not str then
        return ""
    end
    replacement = replacement or ""
    -- Remove invalid UTF-8 sequences
    return tostring(str):gsub("[%z\xc0-\xdf][\x80-\xbf]*", replacement)
        :gsub("[\xe0-\xef][\x80-\xbf][\x80-\xbf]*", replacement)
        :gsub("[\xf0-\xf7][\x80-\xbf][\x80-\xbf][\x80-\xbf]*", replacement)
        :gsub("[\x80-\xbf]", replacement)
        :gsub("[\xc0-\xff]", replacement)
end

function Util.trim(s)
    return tostring(s or ""):match("^%s*(.-)%s*$") or ""
end

function Util.uuid()
    local template = "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"
    return template:gsub("[xy]", function(c)
        local v = math.random(0, 15)
        if c == "x" then
            return string.format("%x", v)
        else
            return string.format("%x", v % 4 + 8)
        end
    end)
end

local function filename_from(name, unsafe)
    if not name then return "unknown" end
    local safe = tostring(name):lower():gsub(unsafe, "_")
    safe = safe:gsub("_+", "_"):gsub("^_", ""):gsub("_$", "")
    if safe == "" then safe = "unknown" end
    return safe
end

-- Non-ASCII bytes stay: replacing them turned every CJK name into "unknown",
-- so unrelated characters shared one chat folder.
function Util.safe_filename(name)
    return filename_from(name, "[^%w_%-\128-\255]")
end

-- What safe_filename returned up to 0.2.1; only used to find existing folders.
function Util.legacy_filename(name)
    return filename_from(name, "[^%w_%-]")
end

function Util.escape_path_segment(segment)
    return tostring(segment or ""):gsub("[\\/:*?\"<>|]", "_")
end

-- Replace `path` with `content` through a temp file: either the whole new file
-- lands or the old one stays. Returns true, or false + error.
function Util.write_file(path, content)
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then
        return false, err
    end
    local ok, write_err = f:write(content)
    -- A full disk usually only shows up when the buffer is flushed on close.
    local closed, close_err = f:close()
    if ok and closed then
        ok, write_err = os.rename(tmp, path)
        if ok then return true end
    end
    os.remove(tmp)
    return false, write_err or close_err
end

-- Deep-clean a table decoded by KOReader's LuaJSON: JSON `null`/`undefined`
-- decode into sentinel functions, so `t.field or default` picks the sentinel
-- (a function) instead of the default. Replace those sentinels with nil.
local function utf8_pair(high, low)
    local code = 0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00)
    return string.char(0xF0 + math.floor(code / 0x40000), 0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

-- KOReader's JSON decoder turns a surrogate pair (an emoji written as two
-- \u escapes) into six invalid bytes. The pair is joined in the text first;
-- such bytes already saved by it are repaired too.
function Util.join_surrogates(text)
    if type(text) ~= "string" then return text end
    if text:find("\\u[dD]") then
        text = text:gsub("(\\*)\\u([dD][89aAbB]%x%x)\\u([dD][c-fC-F]%x%x)", function(slashes, high, low)
            if #slashes % 2 == 0 then
                return slashes .. utf8_pair(tonumber(high, 16), tonumber(low, 16))
            end
        end)
    end
    if text:find("\237[\160-\175]") then
        text = text:gsub("\237([\160-\175])([\128-\191])\237([\176-\191])([\128-\191])",
            function(a, b, c, d)
                local function unit(x, y) return 0xD000 + (x:byte() - 0x80) * 64 + y:byte() - 0x80 end
                return utf8_pair(unit(a, b), unit(c, d))
            end)
    end
    return text
end

function Util.decode_json(text)
    return require("json").decode(Util.join_surrogates(text))
end

function Util.clean_json(value)
    if type(value) ~= "table" then
        return value
    end
    local ok, json = pcall(require, "json")
    if not ok or not json or not json.util then
        return value
    end
    local json_util = json.util
    local stack = { value }
    while #stack > 0 do
        local t = table.remove(stack)
        for k, v in pairs(t) do
            if v == json_util.null or v == json_util.undefined then
                t[k] = nil
            elseif type(v) == "table" then
                table.insert(stack, v)
            end
        end
    end
    return value
end

-- How long ago, in the largest whole unit: "now", "minutes", "hours" or "days"
-- plus the count. The UI turns it into words.
function Util.age(seconds)
    seconds = tonumber(seconds) or 0
    if seconds < 60 then return "now" end
    if seconds < 3600 then return "minutes", math.floor(seconds / 60) end
    if seconds < 86400 then return "hours", math.floor(seconds / 3600) end
    return "days", math.floor(seconds / 86400)
end

return Util
