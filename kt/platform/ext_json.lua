-- Small, bounded JSON helpers for public extension data and model responses.
local M = {}
local LIMIT = 256 * 1024
local DEPTH = 48

local function valid(value, null, depth, seen)
    local t = type(value)
    if value == null then return true end
    if t == "boolean" or t == "string" or t == "nil" then return true end
    if t == "number" then return value == value and math.abs(value) < math.huge end
    if t ~= "table" or depth > DEPTH or seen[value] then return false end
    seen[value] = true
    for k, v in pairs(value) do
        if (type(k) ~= "string" and (type(k) ~= "number" or k < 1 or k % 1 ~= 0))
            or not valid(v, null, depth + 1, seen) then
            seen[value] = nil
            return false
        end
    end
    seen[value] = nil
    return true
end

function M.decode(text)
    if type(text) ~= "string" then return nil, "invalid_json" end
    if #text > LIMIT then return nil, "size_limit" end
    local json = require("json")
    local ok, value = pcall(function()
        -- Strict object/array decoding uses the same Unicode handling as the host.
        return json.decode(require("kt/core/util").join_surrogates(text), true)
    end)
    if not ok or type(value) ~= "table" or not valid(value, json.util.null, 0, {}) then
        return nil, "invalid_json"
    end
    return value
end

function M.encode(value)
    local json = require("json")
    if type(value) ~= "table" or not valid(value, json.util.null, 0, {}) then
        return nil, "invalid_json"
    end
    local ok, encoded = pcall(function() return json.encode(value) end)
    if not ok or type(encoded) ~= "string" then return nil, "invalid_json" end
    if #encoded > LIMIT then return nil, "size_limit" end
    return encoded
end

-- Each extension receives its own table, not a shared mutable module.
function M.create()
    return setmetatable({ decode = M.decode, encode = M.encode }, { __index = function(_, key)
        if key == "null" then return require("json").util.null end
    end })
end

return M
